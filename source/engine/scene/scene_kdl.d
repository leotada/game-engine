/// Bidirectional mapper between `KdlDocument` (`*.dfscene`) and `SceneFile`.
///
/// Preserves exact `SourceSpan`s per entity and property for `validateScene`
/// diagnostics, assigns deterministic pre-order entity IDs, converts
/// `rot=(pitch, yaw, roll)` Euler degrees via `Quat.fromEulerYXZ` / `toEulerYXZ`,
/// and omits `.init` default fields on write.
module engine.scene.scene_kdl;

import std.algorithm : canFind, sort;
import std.array : appender, Appender;
import std.conv : to;
import std.json : JSONType, JSONValue;
import std.math : abs;
import engine.graphics.arch_shape_spec :
    ArchShapeKind, ArchShapeSpec, archShapeKindName, archShapeSpecHalfExtents,
    formatArchShapeUri, makeArchSpec, makeBeveledBoxSpec, makeHollowRoomSpec,
    makePillarSpec, makeRampSpec, makeStairsSpec, parseArchShapeKind,
    parseArchShapeUri;
import engine.graphics.material_params : MaterialParams;
import engine.graphics.material_presets : materialPresetByName;
import engine.math.quat : Quat;
import engine.math.vec : Vec3;
import engine.scene.kdl;
import engine.scene.file.types;

@safe:

struct EntitySourceSpans {
    SourceSpan entity;
    SourceSpan parent;
    SourceSpan visual;
    SourceSpan visualAsset;
    SourceSpan material;
    SourceSpan physics;
    SourceSpan light;
    SourceSpan[string] propSpans;
}

struct SceneSourceMap {
    string path;
    SourceSpan sceneSpan;
    EntitySourceSpans[uint] entities;
    SourceSpan[string] sceneProps;
}

struct SceneKdlParseResult {
    SceneFile scene;
    SceneSourceMap spans;
    SceneValidationIssue[] parseErrors;

    bool ok() const pure nothrow @nogc {
        return parseErrors.length == 0;
    }
}

/// Parse `.dfscene` KDL text and return `SceneFile`. Throws on syntax or structural error.
SceneFile parseSceneKdl(string text) {
    auto res = parseSceneKdlWithSpans(text, "");
    if (!res.ok) {
        auto first = res.parseErrors[0];
        if (first.span.valid())
            throw new KdlParseException(first.span,
                first.span.line.to!string ~ ":" ~ first.span.col.to!string ~ ": " ~ first.message);
        throw new Exception(first.message);
    }
    return res.scene;
}

/// Parse `.dfscene` KDL text, collecting syntax/structural issues with exact `SourceSpan`s.
SceneKdlParseResult parseSceneKdlWithSpans(string text, string path = "") {
    SceneKdlParseResult res;
    res.spans.path = path;
    res.scene.schemaVersion = sceneSchemaVersion;
    res.scene.meta.units = "meters";

    KdlDocument doc;
    try {
        doc = parseKdl(text);
    } catch (KdlParseException e) {
        res.parseErrors ~= SceneValidationIssue(
            SceneValidationCode.syntaxError, e.msg, 0, e.span);
        return res;
    }

    auto ctx = KdlParseContext(&res);
    foreach (ref const node; doc.nodes)
        ctx.parseTopLevelNode(node);
    ctx.resolveNamedParents();

    // Mark v2 if v2 features are present.
    if (res.scene.hasCellBounds || res.scene.assetLinks.length > 0 || res.scene.hasChunkManifest) {
        res.scene.schemaVersion = sceneSchemaVersionV2;
    } else {
        foreach (ref e; res.scene.entities) {
            if (e.hasVisual && e.visual.hasAssetGuid) {
                res.scene.schemaVersion = sceneSchemaVersionV2;
                break;
            }
        }
    }

    return res;
}

private struct PendingParentRef {
    size_t entityIndex;
    string targetName;
    SourceSpan span;
}

private struct KdlParseContext {
    SceneKdlParseResult* res;
    uint nextAutoId = 1;
    bool[uint] usedIds;
    uint[string] nameToId;
    PendingParentRef[] pendingParents;
    int[string] stringIndex;

    void addErr(SceneValidationCode code, string msg, uint entityId, SourceSpan span) scope {
        res.parseErrors ~= SceneValidationIssue(code, msg, entityId, span);
    }

    int intern(string s) scope {
        if (auto p = s in stringIndex)
            return *p;
        immutable idx = cast(int) res.scene.strings.length;
        res.scene.strings ~= s;
        stringIndex[s] = idx;
        return idx;
    }

    uint allocId() scope {
        while (nextAutoId in usedIds)
            nextAutoId++;
        immutable id = nextAutoId++;
        usedIds[id] = true;
        return id;
    }

    void parseTopLevelNode(const ref KdlNode node) scope {
        switch (node.name) {
            case "scene":
                parseSceneHeader(node);
                break;
            case "fog":
                parseFogNode(node, 0);
                break;
            case "entity":
                parseEntityNode(node, sceneNoParent, false);
                break;
            case "cellBounds":
                parseCellBoundsNode(node);
                break;
            case "assetLink":
                parseAssetLinkNode(node);
                break;
            case "chunks":
                parseChunksNode(node);
                break;
            default:
                addErr(SceneValidationCode.unknownNode,
                    "unknown top-level node '" ~ node.name ~ "'", 0, node.span);
                break;
        }
    }

    void parseSceneHeader(const ref KdlNode node) scope {
        res.spans.sceneSpan = node.span;
        if (node.args.length > 1) {
            addErr(SceneValidationCode.invalidType,
                "scene accepts at most 1 positional argument (name)", 0, node.args[1].span);
        }
        if (node.args.length >= 1) {
            if (node.args[0].value.kind != KdlValueKind.string_) {
                addErr(SceneValidationCode.invalidType,
                    "scene name must be a string", 0, node.args[0].span);
            } else {
                res.scene.meta.name = node.args[0].value.strVal;
            }
        }
        bool[string] seenKeys;
        foreach (ref const p; node.props) {
            if (p.key in seenKeys) {
                addErr(SceneValidationCode.conflictingProperty,
                    "duplicate property 'scene." ~ p.key ~ "'", 0, p.span);
                continue;
            }
            seenKeys[p.key] = true;
            res.spans.sceneProps[p.key] = p.valueSpan;
            switch (p.key) {
                case "ibl", "iblPreset":
                    if (auto s = expectStringOrIdent(p.value, "scene." ~ p.key, 0, p.valueSpan))
                        res.scene.settings.iblPreset = s;
                    break;
                case "lighting", "lightingPreset":
                    if (auto s = expectStringOrIdent(p.value, "scene." ~ p.key, 0, p.valueSpan))
                        res.scene.settings.lightingPreset = s;
                    break;
                case "units":
                    if (auto s = expectString(p.value, "scene.units", 0, p.valueSpan))
                        res.scene.meta.units = s;
                    break;
                case "gravity":
                    float[3] g;
                    if (expectFloat3(p.value, "scene.gravity", 0, p.valueSpan, g))
                        res.scene.settings.gravity = g;
                    break;
                case "version":
                    int v;
                    if (expectInt(p.value, "scene.version", 0, p.valueSpan, v))
                        res.scene.schemaVersion = v;
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'scene." ~ p.key ~ "'", 0, p.span);
                    break;
            }
        }
        foreach (ref const child; node.children) {
            if (child.name == "fog")
                parseFogNode(child, 0);
            else
                addErr(SceneValidationCode.unknownNode,
                    "unknown child node '" ~ child.name ~ "' in scene", 0, child.span);
        }
    }

    void parseFogNode(const ref KdlNode node, uint entityId) scope {
        res.scene.settings.hasFog = true;
        if (node.args.length > 0)
            addErr(SceneValidationCode.invalidType, "fog takes no positional arguments", entityId, node.args[0].span);
        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty, "duplicate property 'fog." ~ p.key ~ "'", entityId, p.span);
                continue;
            }
            seen[p.key] = true;
            res.spans.sceneProps["fog." ~ p.key] = p.valueSpan;
            switch (p.key) {
                case "enabled":
                    bool b;
                    if (expectBool(p.value, "fog.enabled", entityId, p.valueSpan, b))
                        res.scene.settings.fog.enabled = b;
                    break;
                case "color":
                    float[3] c;
                    if (expectFloat3(p.value, "fog.color", entityId, p.valueSpan, c))
                        res.scene.settings.fog.color = c;
                    break;
                case "density":
                    float f;
                    if (expectFloat(p.value, "fog.density", entityId, p.valueSpan, f))
                        res.scene.settings.fog.density = f;
                    break;
                case "heightBase":
                    float f;
                    if (expectFloat(p.value, "fog.heightBase", entityId, p.valueSpan, f))
                        res.scene.settings.fog.heightBase = f;
                    break;
                case "heightFalloff":
                    float f;
                    if (expectFloat(p.value, "fog.heightFalloff", entityId, p.valueSpan, f))
                        res.scene.settings.fog.heightFalloff = f;
                    break;
                case "startDistance":
                    float f;
                    if (expectFloat(p.value, "fog.startDistance", entityId, p.valueSpan, f))
                        res.scene.settings.fog.startDistance = f;
                    break;
                case "maxOpacity":
                    float f;
                    if (expectFloat(p.value, "fog.maxOpacity", entityId, p.valueSpan, f))
                        res.scene.settings.fog.maxOpacity = f;
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'fog." ~ p.key ~ "'", entityId, p.span);
                    break;
            }
        }
        if (node.children.length > 0)
            addErr(SceneValidationCode.unknownNode, "fog cannot have child nodes", entityId, node.children[0].span);
    }

    void parseEntityNode(const ref KdlNode node, uint enclosingParentId, bool hasEnclosingParent) scope {
        SceneEntityData e;
        EntitySourceSpans esp;
        esp.entity = node.span;

        string entityName;
        if (node.args.length > 1) {
            addErr(SceneValidationCode.invalidType,
                "entity accepts at most 1 positional argument (name)", 0, node.args[1].span);
        }
        if (node.args.length >= 1) {
            if (node.args[0].value.kind != KdlValueKind.string_) {
                addErr(SceneValidationCode.invalidType,
                    "entity name must be a string", 0, node.args[0].span);
            } else {
                entityName = node.args[0].value.strVal;
                e.hasName = true;
                e.name = intern(entityName);
            }
        }

        // Determine explicit id first if provided, else assign deterministically.
        bool hasExplicitId = false;
        uint explicitId = 0;
        foreach (ref const p; node.props) {
            if (p.key == "id") {
                int v;
                if (expectInt(p.value, "entity.id", 0, p.valueSpan, v) && v > 0) {
                    hasExplicitId = true;
                    explicitId = cast(uint) v;
                } else if (v <= 0) {
                    addErr(SceneValidationCode.outOfRange, "entity.id must be >= 1", 0, p.valueSpan);
                }
                break;
            }
        }
        if (hasExplicitId) {
            e.id = explicitId;
            if (explicitId in usedIds) {
                addErr(SceneValidationCode.duplicateEntityId,
                    "duplicate entity id " ~ explicitId.to!string, explicitId, node.span);
            }
            usedIds[explicitId] = true;
        } else {
            e.id = allocId();
        }
        if (entityName.length > 0 && entityName !in nameToId)
            nameToId[entityName] = e.id;

        e.parent = enclosingParentId;

        bool sawRot = false;
        bool sawQuat = false;
        bool[string] seenKeys;
        string pendingParentName;
        SourceSpan pendingParentSpan;

        foreach (ref const p; node.props) {
            if (p.key in seenKeys) {
                addErr(SceneValidationCode.conflictingProperty,
                    "duplicate property 'entity." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seenKeys[p.key] = true;
            esp.propSpans[p.key] = p.valueSpan;

            switch (p.key) {
                case "id":
                    break; // already handled
                case "parent":
                    esp.parent = p.valueSpan;
                    if (hasEnclosingParent) {
                        addErr(SceneValidationCode.conflictingProperty,
                            "nested entity cannot also specify 'parent='", e.id, p.span);
                    } else if (p.value.kind == KdlValueKind.int_) {
                        if (p.value.intVal < 0)
                            addErr(SceneValidationCode.outOfRange, "entity.parent must be >= 0", e.id, p.valueSpan);
                        else
                            e.parent = cast(uint) p.value.intVal;
                    } else if (p.value.kind == KdlValueKind.string_ || p.value.kind == KdlValueKind.ident) {
                        pendingParentName = p.value.strVal;
                        pendingParentSpan = p.valueSpan;
                    } else {
                        addErr(SceneValidationCode.invalidType,
                            "entity.parent must be an entity name or id", e.id, p.valueSpan);
                    }
                    break;
                case "pos":
                    float[3] v;
                    if (expectFloat3(p.value, "entity.pos", e.id, p.valueSpan, v))
                        e.transform.pos = v;
                    break;
                case "rot":
                    if (sawQuat) {
                        addErr(SceneValidationCode.conflictingProperty,
                            "entity cannot specify both 'rot' and 'quat'", e.id, p.span);
                        break;
                    }
                    sawRot = true;
                    float[3] deg;
                    if (expectFloat3(p.value, "entity.rot", e.id, p.valueSpan, deg)) {
                        immutable q = Quat.fromEulerYXZ(Vec3(deg[0], deg[1], deg[2]));
                        e.transform.rot = [q.x, q.y, q.z, q.w];
                    }
                    break;
                case "quat":
                    if (sawRot) {
                        addErr(SceneValidationCode.conflictingProperty,
                            "entity cannot specify both 'rot' and 'quat'", e.id, p.span);
                        break;
                    }
                    sawQuat = true;
                    float[4] q;
                    if (expectFloat4(p.value, "entity.quat", e.id, p.valueSpan, q))
                        e.transform.rot = q;
                    break;
                case "scale":
                    float[3] s;
                    if (expectFloat3(p.value, "entity.scale", e.id, p.valueSpan, s))
                        e.transform.scale = s;
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'entity." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }

        // Reserve entity slot in pre-order before recursing into children.
        immutable entityIdx = res.scene.entities.length;
        res.scene.entities ~= e;
        if (pendingParentName.length > 0)
            pendingParents ~= PendingParentRef(entityIdx, pendingParentName, pendingParentSpan);

        foreach (ref const child; node.children) {
            switch (child.name) {
                case "mesh":
                case "cube":
                case "sphere":
                case "plane":
                case "visual":
                    parseVisualNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "beveledBox":
                case "ramp":
                case "stairs":
                case "pillar":
                case "arch":
                case "hollowRoom":
                    parseArchShapeNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "material":
                    parseMaterialNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "physics":
                    parsePhysicsNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "light":
                    parseLightNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "component":
                    parseComponentNode(child, res.scene.entities[entityIdx], esp);
                    break;
                case "entity":
                    parseEntityNode(child, res.scene.entities[entityIdx].id, true);
                    break;
                default:
                    addErr(SceneValidationCode.unknownNode,
                        "unknown child node '" ~ child.name ~ "' in entity", e.id, child.span);
                    break;
            }
        }

        res.spans.entities[e.id] = esp;
    }

    void resolveNamedParents() scope {
        foreach (ref pr; pendingParents) {
            if (auto pid = pr.targetName in nameToId) {
                res.scene.entities[pr.entityIndex].parent = *pid;
            } else {
                addErr(SceneValidationCode.missingParent,
                    "parent entity '" ~ pr.targetName ~ "' not found",
                    res.scene.entities[pr.entityIndex].id, pr.span);
            }
        }
    }

    void parseVisualNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope {
        if (e.hasVisual) {
            addErr(SceneValidationCode.conflictingProperty,
                "entity has multiple visual nodes", e.id, node.span);
            return;
        }
        e.hasVisual = true;
        esp.visual = node.span;

        if (node.name == "mesh") {
            e.visual.hasKind = true;
            e.visual.kind = "mesh";
            if (node.args.length != 1) {
                addErr(SceneValidationCode.invalidType,
                    "mesh requires 1 positional asset path string", e.id, node.span);
            } else if (auto s = expectString(node.args[0].value, "mesh.asset", e.id, node.args[0].span)) {
                e.visual.hasAsset = true;
                e.visual.asset = intern(s);
                esp.visualAsset = node.args[0].span;
            }
        } else if (node.name == "cube" || node.name == "sphere" || node.name == "plane") {
            e.visual.hasKind = true;
            e.visual.kind = node.name;
            if (node.args.length > 0)
                addErr(SceneValidationCode.invalidType,
                    node.name ~ " takes no positional arguments", e.id, node.args[0].span);
        } else {
            // generic `visual`
            if (node.args.length > 1)
                addErr(SceneValidationCode.invalidType,
                    "visual takes at most 1 positional kind", e.id, node.args[1].span);
            if (node.args.length == 1) {
                if (auto k = expectStringOrIdent(node.args[0].value, "visual.kind", e.id, node.args[0].span)) {
                    e.visual.hasKind = true;
                    e.visual.kind = k;
                }
            }
        }

        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty, "duplicate property 'visual." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seen[p.key] = true;
            esp.propSpans["visual." ~ p.key] = p.valueSpan;
            switch (p.key) {
                case "kind":
                    if (auto k = expectStringOrIdent(p.value, "visual.kind", e.id, p.valueSpan)) {
                        e.visual.hasKind = true;
                        e.visual.kind = k;
                    }
                    break;
                case "asset":
                    if (auto a = expectString(p.value, "visual.asset", e.id, p.valueSpan)) {
                        e.visual.hasAsset = true;
                        e.visual.asset = intern(a);
                        esp.visualAsset = p.valueSpan;
                    }
                    break;
                case "guid", "assetGuid":
                    if (auto g = expectString(p.value, "visual.assetGuid", e.id, p.valueSpan)) {
                        e.visual.hasAssetGuid = true;
                        e.visual.assetGuid = g;
                    }
                    break;
                case "halfExtents":
                    float[3] he;
                    if (expectFloat3(p.value, "visual.halfExtents", e.id, p.valueSpan, he)) {
                        e.visual.hasHalfExtents = true;
                        e.visual.halfExtents = he;
                    }
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'visual." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }
        if (node.children.length > 0)
            addErr(SceneValidationCode.unknownNode, node.name ~ " cannot have child nodes", e.id, node.children[0].span);
    }

    void parseArchShapeNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope {
        if (e.hasVisual) {
            addErr(SceneValidationCode.conflictingProperty,
                "entity has multiple visual nodes", e.id, node.span);
            return;
        }
        ArchShapeKind kind;
        if (!parseArchShapeKind(node.name, kind)) {
            addErr(SceneValidationCode.unknownNode,
                "unknown architectural shape '" ~ node.name ~ "'", e.id, node.span);
            return;
        }
        if (node.args.length > 0) {
            addErr(SceneValidationCode.invalidType,
                node.name ~ " takes named properties, not positional arguments", e.id, node.args[0].span);
        }
        if (node.children.length > 0) {
            addErr(SceneValidationCode.unknownNode,
                node.name ~ " cannot have child nodes", e.id, node.children[0].span);
        }

        e.hasVisual = true;
        esp.visual = node.span;

        // Defaults matching arch_shape_spec
        float[3] sz = [1.0f, 1.0f, 1.0f];
        float width = 2.0f, height = 2.0f, length = 3.0f, depth = 3.0f;
        float radius = 0.35f, capHeight = 0.15f;
        float span = 2.4f, thickness = 0.35f;
        float bevel = 0.03f, wallThickness = 0.25f, doorWidth = 1.4f, doorHeight = 2.4f;
        int steps = 8, segments = 16;

        if (kind == ArchShapeKind.ramp) { width = 2.0f; height = 1.0f; length = 3.0f; }
        if (kind == ArchShapeKind.pillar) { height = 3.0f; segments = 16; }
        if (kind == ArchShapeKind.arch) { height = 3.2f; depth = 0.6f; segments = 12; }
        if (kind == ArchShapeKind.hollowRoom) { sz = [8.0f, 4.0f, 8.0f]; }

        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty,
                    "duplicate property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seen[p.key] = true;
            esp.propSpans["visual." ~ p.key] = p.valueSpan;

            switch (p.key) {
                case "size", "innerSize":
                    expectFloat3(p.value, node.name ~ "." ~ p.key, e.id, p.valueSpan, sz);
                    width = sz[0]; height = sz[1]; length = sz[2]; depth = sz[2];
                    break;
                case "bevel":
                    if (kind == ArchShapeKind.beveledBox)
                        expectFloat(p.value, "beveledBox.bevel", e.id, p.valueSpan, bevel);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "width", "w":
                    expectFloat(p.value, node.name ~ "." ~ p.key, e.id, p.valueSpan, width);
                    sz[0] = width;
                    break;
                case "height", "h":
                    expectFloat(p.value, node.name ~ "." ~ p.key, e.id, p.valueSpan, height);
                    sz[1] = height;
                    break;
                case "length", "l":
                    expectFloat(p.value, node.name ~ "." ~ p.key, e.id, p.valueSpan, length);
                    sz[2] = length;
                    break;
                case "depth", "d":
                    expectFloat(p.value, node.name ~ "." ~ p.key, e.id, p.valueSpan, depth);
                    sz[2] = depth;
                    break;
                case "steps":
                    if (kind == ArchShapeKind.stairs)
                        expectInt(p.value, "stairs.steps", e.id, p.valueSpan, steps);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "radius", "r":
                    if (kind == ArchShapeKind.pillar)
                        expectFloat(p.value, "pillar.radius", e.id, p.valueSpan, radius);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "capHeight", "cap":
                    if (kind == ArchShapeKind.pillar)
                        expectFloat(p.value, "pillar.capHeight", e.id, p.valueSpan, capHeight);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "segments", "seg":
                    if (kind == ArchShapeKind.pillar || kind == ArchShapeKind.arch)
                        expectInt(p.value, node.name ~ ".segments", e.id, p.valueSpan, segments);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "span":
                    if (kind == ArchShapeKind.arch)
                        expectFloat(p.value, "arch.span", e.id, p.valueSpan, span);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "thickness", "t":
                    if (kind == ArchShapeKind.arch)
                        expectFloat(p.value, "arch.thickness", e.id, p.valueSpan, thickness);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "wallThickness", "wall":
                    if (kind == ArchShapeKind.hollowRoom)
                        expectFloat(p.value, "hollowRoom.wallThickness", e.id, p.valueSpan, wallThickness);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "doorWidth":
                    if (kind == ArchShapeKind.hollowRoom)
                        expectFloat(p.value, "hollowRoom.doorWidth", e.id, p.valueSpan, doorWidth);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                case "doorHeight":
                    if (kind == ArchShapeKind.hollowRoom)
                        expectFloat(p.value, "hollowRoom.doorHeight", e.id, p.valueSpan, doorHeight);
                    else
                        addErr(SceneValidationCode.unknownProperty, "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property '" ~ node.name ~ "." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }

        ArchShapeSpec spec;
        final switch (kind) {
            case ArchShapeKind.beveledBox:
                spec = makeBeveledBoxSpec(Vec3(sz[0], sz[1], sz[2]), bevel);
                break;
            case ArchShapeKind.ramp:
                spec = makeRampSpec(width, height, length);
                break;
            case ArchShapeKind.stairs:
                spec = makeStairsSpec(width, height, depth, steps > 0 ? cast(uint) steps : 1);
                break;
            case ArchShapeKind.pillar:
                spec = makePillarSpec(radius, height, segments >= 3 ? cast(uint) segments : 3, capHeight);
                break;
            case ArchShapeKind.arch:
                spec = makeArchSpec(span, height, depth, thickness, segments >= 3 ? cast(uint) segments : 3);
                break;
            case ArchShapeKind.hollowRoom:
                spec = makeHollowRoomSpec(Vec3(sz[0], sz[1], sz[2]), wallThickness, doorWidth, doorHeight);
                break;
        }

        immutable uri = formatArchShapeUri(spec);
        immutable he = archShapeSpecHalfExtents(spec);
        e.visual.hasKind = true;
        e.visual.kind = "mesh";
        e.visual.hasAsset = true;
        e.visual.asset = intern(uri);
        e.visual.hasHalfExtents = true;
        e.visual.halfExtents = [he.x, he.y, he.z];
    }

    void parseMaterialNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope {
        if (e.hasMaterial) {
            addErr(SceneValidationCode.conflictingProperty, "entity has multiple material nodes", e.id, node.span);
            return;
        }
        e.hasMaterial = true;
        esp.material = node.span;

        if (node.args.length > 1) {
            addErr(SceneValidationCode.invalidType, "material takes at most 1 positional preset", e.id, node.args[1].span);
        } else if (node.args.length == 1) {
            if (auto pr = expectStringOrIdent(node.args[0].value, "material.preset", e.id, node.args[0].span))
                e.material.preset = pr;
        }
        foreach (ref const p; node.props) {
            if (p.key == "preset") {
                if (auto s = expectStringOrIdent(p.value, "material.preset", e.id, p.valueSpan))
                    e.material.preset = s;
                break;
            }
        }
        if (e.material.preset.length > 0) {
            MaterialParams mp;
            if (materialPresetByName(e.material.preset, mp)) {
                applyMaterialParamsToData(mp, e.material);
                e.material.presetApplied = true;
            }
        }

        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty, "duplicate property 'material." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seen[p.key] = true;
            esp.propSpans["material." ~ p.key] = p.valueSpan;

            switch (p.key) {
                case "preset":
                    if (auto s = expectStringOrIdent(p.value, "material.preset", e.id, p.valueSpan))
                        e.material.preset = s;
                    break;
                case "baseColor":
                    expectFloat3(p.value, "material.baseColor", e.id, p.valueSpan, e.material.baseColor);
                    break;
                case "baseWeight":
                    expectFloat(p.value, "material.baseWeight", e.id, p.valueSpan, e.material.baseWeight);
                    break;
                case "baseMetalness":
                    expectFloat(p.value, "material.baseMetalness", e.id, p.valueSpan, e.material.baseMetalness);
                    break;
                case "baseDiffuseRoughness":
                    expectFloat(p.value, "material.baseDiffuseRoughness", e.id, p.valueSpan, e.material.baseDiffuseRoughness);
                    break;
                case "specularWeight":
                    expectFloat(p.value, "material.specularWeight", e.id, p.valueSpan, e.material.specularWeight);
                    break;
                case "specularRoughness":
                    expectFloat(p.value, "material.specularRoughness", e.id, p.valueSpan, e.material.specularRoughness);
                    break;
                case "specularColor":
                    expectFloat3(p.value, "material.specularColor", e.id, p.valueSpan, e.material.specularColor);
                    break;
                case "specularIor":
                    expectFloat(p.value, "material.specularIor", e.id, p.valueSpan, e.material.specularIor);
                    break;
                case "specularAnisotropy":
                    expectFloat(p.value, "material.specularAnisotropy", e.id, p.valueSpan, e.material.specularAnisotropy);
                    break;
                case "anisotropyRotation":
                    expectFloat(p.value, "material.anisotropyRotation", e.id, p.valueSpan, e.material.anisotropyRotation);
                    break;
                case "coatWeight":
                    expectFloat(p.value, "material.coatWeight", e.id, p.valueSpan, e.material.coatWeight);
                    break;
                case "coatColor":
                    expectFloat3(p.value, "material.coatColor", e.id, p.valueSpan, e.material.coatColor);
                    break;
                case "coatRoughness":
                    expectFloat(p.value, "material.coatRoughness", e.id, p.valueSpan, e.material.coatRoughness);
                    break;
                case "coatIor":
                    expectFloat(p.value, "material.coatIor", e.id, p.valueSpan, e.material.coatIor);
                    break;
                case "coatDarkening":
                    expectFloat(p.value, "material.coatDarkening", e.id, p.valueSpan, e.material.coatDarkening);
                    break;
                case "fuzzWeight":
                    expectFloat(p.value, "material.fuzzWeight", e.id, p.valueSpan, e.material.fuzzWeight);
                    break;
                case "fuzzColor":
                    expectFloat3(p.value, "material.fuzzColor", e.id, p.valueSpan, e.material.fuzzColor);
                    break;
                case "fuzzRoughness":
                    expectFloat(p.value, "material.fuzzRoughness", e.id, p.valueSpan, e.material.fuzzRoughness);
                    break;
                case "thinFilmWeight":
                    expectFloat(p.value, "material.thinFilmWeight", e.id, p.valueSpan, e.material.thinFilmWeight);
                    break;
                case "thinFilmThickness":
                    expectFloat(p.value, "material.thinFilmThickness", e.id, p.valueSpan, e.material.thinFilmThickness);
                    break;
                case "thinFilmThicknessMin":
                    expectFloat(p.value, "material.thinFilmThicknessMin", e.id, p.valueSpan, e.material.thinFilmThicknessMin);
                    break;
                case "thinFilmIor":
                    expectFloat(p.value, "material.thinFilmIor", e.id, p.valueSpan, e.material.thinFilmIor);
                    break;
                case "emissionColor":
                    expectFloat3(p.value, "material.emissionColor", e.id, p.valueSpan, e.material.emissionColor);
                    break;
                case "emissionLuminance":
                    expectFloat(p.value, "material.emissionLuminance", e.id, p.valueSpan, e.material.emissionLuminance);
                    break;
                case "geometryOpacity":
                    expectFloat(p.value, "material.geometryOpacity", e.id, p.valueSpan, e.material.geometryOpacity);
                    break;
                case "transmissionColor":
                    expectFloat3(p.value, "material.transmissionColor", e.id, p.valueSpan, e.material.transmissionColor);
                    break;
                case "transmissionWeight":
                    expectFloat(p.value, "material.transmissionWeight", e.id, p.valueSpan, e.material.transmissionWeight);
                    break;
                case "transmissionDepth":
                    expectFloat(p.value, "material.transmissionDepth", e.id, p.valueSpan, e.material.transmissionDepth);
                    break;
                case "transmissionDispersion":
                    expectFloat(p.value, "material.transmissionDispersion", e.id, p.valueSpan, e.material.transmissionDispersion);
                    break;
                case "transmissionThickness":
                    expectFloat(p.value, "material.transmissionThickness", e.id, p.valueSpan, e.material.transmissionThickness);
                    break;
                case "subsurfaceWeight":
                    expectFloat(p.value, "material.subsurfaceWeight", e.id, p.valueSpan, e.material.subsurfaceWeight);
                    break;
                case "subsurfaceColor":
                    expectFloat3(p.value, "material.subsurfaceColor", e.id, p.valueSpan, e.material.subsurfaceColor);
                    break;
                case "subsurfaceRadius":
                    expectFloat(p.value, "material.subsurfaceRadius", e.id, p.valueSpan, e.material.subsurfaceRadius);
                    break;
                case "subsurfaceRadiusScale":
                    expectFloat3(p.value, "material.subsurfaceRadiusScale", e.id, p.valueSpan, e.material.subsurfaceRadiusScale);
                    break;
                case "subsurfaceAnisotropy":
                    expectFloat(p.value, "material.subsurfaceAnisotropy", e.id, p.valueSpan, e.material.subsurfaceAnisotropy);
                    break;
                case "flags":
                    int f;
                    if (expectInt(p.value, "material.flags", e.id, p.valueSpan, f) && f >= 0)
                        e.material.flags = cast(uint) f;
                    else if (f < 0)
                        addErr(SceneValidationCode.outOfRange, "material.flags must be >= 0", e.id, p.valueSpan);
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'material." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }
        if (node.children.length > 0)
            addErr(SceneValidationCode.unknownNode, "material cannot have child nodes", e.id, node.children[0].span);
    }

    void parsePhysicsNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope {
        if (e.hasPhysics) {
            addErr(SceneValidationCode.conflictingProperty, "entity has multiple physics nodes", e.id, node.span);
            return;
        }
        e.hasPhysics = true;
        esp.physics = node.span;

        enum motions = ["static", "dynamic", "kinematic"];
        enum shapes = ["primitive", "convexHull", "triangleMesh"];
        bool sawMotionArg = false;
        bool sawShapeArg = false;
        foreach (ref const a; node.args) {
            if (a.value.kind != KdlValueKind.ident && a.value.kind != KdlValueKind.string_) {
                addErr(SceneValidationCode.invalidType, "physics positional arg must be motion or shape identifier", e.id, a.span);
                continue;
            }
            immutable s = a.value.strVal;
            if (motions.canFind(s)) {
                if (sawMotionArg)
                    addErr(SceneValidationCode.conflictingProperty, "duplicate physics motion argument", e.id, a.span);
                sawMotionArg = true;
                e.physics.motion = s;
                esp.propSpans["physics.motion"] = a.span;
            } else if (shapes.canFind(s)) {
                if (sawShapeArg)
                    addErr(SceneValidationCode.conflictingProperty, "duplicate physics shape argument", e.id, a.span);
                sawShapeArg = true;
                e.physics.shape = s;
                esp.propSpans["physics.shape"] = a.span;
            } else {
                addErr(SceneValidationCode.invalidEnum,
                    "unknown physics argument '" ~ s ~ "' (expected motion or shape)", e.id, a.span);
            }
        }

        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty, "duplicate property 'physics." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seen[p.key] = true;
            esp.propSpans["physics." ~ p.key] = p.valueSpan;
            switch (p.key) {
                case "enabled":
                    expectBool(p.value, "physics.enabled", e.id, p.valueSpan, e.physics.enabled);
                    break;
                case "motion":
                    if (auto s = expectStringOrIdent(p.value, "physics.motion", e.id, p.valueSpan))
                        e.physics.motion = s;
                    break;
                case "shape":
                    if (auto s = expectStringOrIdent(p.value, "physics.shape", e.id, p.valueSpan))
                        e.physics.shape = s;
                    break;
                case "friction":
                    expectFloat(p.value, "physics.friction", e.id, p.valueSpan, e.physics.friction);
                    break;
                case "restitution":
                    expectFloat(p.value, "physics.restitution", e.id, p.valueSpan, e.physics.restitution);
                    break;
                case "mass":
                    expectFloat(p.value, "physics.mass", e.id, p.valueSpan, e.physics.mass);
                    break;
                case "linearDamping":
                    expectFloat(p.value, "physics.linearDamping", e.id, p.valueSpan, e.physics.linearDamping);
                    break;
                case "angularDamping":
                    expectFloat(p.value, "physics.angularDamping", e.id, p.valueSpan, e.physics.angularDamping);
                    break;
                case "maxHullVertices":
                    int v;
                    if (expectInt(p.value, "physics.maxHullVertices", e.id, p.valueSpan, v) && v >= 0)
                        e.physics.maxHullVertices = cast(uint) v;
                    else if (v < 0)
                        addErr(SceneValidationCode.outOfRange, "physics.maxHullVertices must be >= 0", e.id, p.valueSpan);
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'physics." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }
        if (node.children.length > 0)
            addErr(SceneValidationCode.unknownNode, "physics cannot have child nodes", e.id, node.children[0].span);
    }

    void parseLightNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope {
        if (e.hasLight) {
            addErr(SceneValidationCode.conflictingProperty, "entity has multiple light nodes", e.id, node.span);
            return;
        }
        e.hasLight = true;
        esp.light = node.span;

        if (node.args.length > 1) {
            addErr(SceneValidationCode.invalidType, "light takes at most 1 positional type", e.id, node.args[1].span);
        } else if (node.args.length == 1) {
            if (auto t = expectStringOrIdent(node.args[0].value, "light.type", e.id, node.args[0].span)) {
                e.light.type = t;
                esp.propSpans["light.type"] = node.args[0].span;
            }
        }

        bool[string] seen;
        foreach (ref const p; node.props) {
            if (p.key in seen) {
                addErr(SceneValidationCode.conflictingProperty, "duplicate property 'light." ~ p.key ~ "'", e.id, p.span);
                continue;
            }
            seen[p.key] = true;
            esp.propSpans["light." ~ p.key] = p.valueSpan;
            switch (p.key) {
                case "type":
                    if (auto t = expectStringOrIdent(p.value, "light.type", e.id, p.valueSpan))
                        e.light.type = t;
                    break;
                case "color":
                    expectFloat3(p.value, "light.color", e.id, p.valueSpan, e.light.color);
                    break;
                case "intensity":
                    expectFloat(p.value, "light.intensity", e.id, p.valueSpan, e.light.intensity);
                    break;
                case "range":
                    expectFloat(p.value, "light.range", e.id, p.valueSpan, e.light.range);
                    break;
                case "innerConeDeg":
                    expectFloat(p.value, "light.innerConeDeg", e.id, p.valueSpan, e.light.innerConeDeg);
                    break;
                case "outerConeDeg":
                    expectFloat(p.value, "light.outerConeDeg", e.id, p.valueSpan, e.light.outerConeDeg);
                    break;
                case "shadows", "castShadows":
                    expectBool(p.value, "light." ~ p.key, e.id, p.valueSpan, e.light.castShadows);
                    break;
                default:
                    addErr(SceneValidationCode.unknownProperty,
                        "unknown property 'light." ~ p.key ~ "'", e.id, p.span);
                    break;
            }
        }
        if (node.children.length > 0)
            addErr(SceneValidationCode.unknownNode, "light cannot have child nodes", e.id, node.children[0].span);
    }

    void parseComponentNode(const ref KdlNode node, ref SceneEntityData e, ref EntitySourceSpans esp) scope @trusted {
        if (node.args.length != 1) {
            addErr(SceneValidationCode.invalidType,
                "component requires 1 positional type name", e.id, node.span);
            return;
        }
        auto typeName = expectStringOrIdent(node.args[0].value, "component.type", e.id, node.args[0].span);
        if (typeName.length == 0)
            return;
        JSONValue obj = JSONValue(string[string].init);
        foreach (ref const p; node.props) {
            esp.propSpans["component." ~ typeName ~ "." ~ p.key] = p.valueSpan;
            obj[p.key] = kdlValueToJson(p.value);
        }
        e.customComponents ~= SceneComponentData(typeName, obj);
    }

    void parseCellBoundsNode(const ref KdlNode node) scope {
        res.scene.hasCellBounds = true;
        foreach (ref const p; node.props) {
            if (p.key == "min")
                expectFloat3(p.value, "cellBounds.min", 0, p.valueSpan, res.scene.cellBounds.min);
            else if (p.key == "max")
                expectFloat3(p.value, "cellBounds.max", 0, p.valueSpan, res.scene.cellBounds.max);
            else
                addErr(SceneValidationCode.unknownProperty, "unknown property 'cellBounds." ~ p.key ~ "'", 0, p.span);
        }
    }

    void parseAssetLinkNode(const ref KdlNode node) scope {
        if (node.args.length < 2) {
            addErr(SceneValidationCode.invalidType, "assetLink requires <guid> <path>", 0, node.span);
            return;
        }
        SceneAssetLink link;
        link.guid = expectString(node.args[0].value, "assetLink.guid", 0, node.args[0].span);
        auto pathStr = expectString(node.args[1].value, "assetLink.path", 0, node.args[1].span);
        link.path = intern(pathStr);
        foreach (ref const p; node.props) {
            if (p.key == "kind")
                link.kind = expectStringOrIdent(p.value, "assetLink.kind", 0, p.valueSpan);
            else
                addErr(SceneValidationCode.unknownProperty, "unknown property 'assetLink." ~ p.key ~ "'", 0, p.span);
        }
        res.scene.assetLinks ~= link;
    }

    void parseChunksNode(const ref KdlNode node) scope {
        res.scene.hasChunkManifest = true;
        foreach (ref const p; node.props) {
            if (p.key == "cellSize")
                expectFloat(p.value, "chunks.cellSize", 0, p.valueSpan, res.scene.chunkManifest.cellSize);
            else if (p.key == "loadRadius")
                expectFloat(p.value, "chunks.loadRadius", 0, p.valueSpan, res.scene.chunkManifest.loadRadius);
            else if (p.key == "unloadRadius")
                expectFloat(p.value, "chunks.unloadRadius", 0, p.valueSpan, res.scene.chunkManifest.unloadRadius);
            else
                addErr(SceneValidationCode.unknownProperty, "unknown property 'chunks." ~ p.key ~ "'", 0, p.span);
        }
        foreach (ref const child; node.children) {
            if (child.name != "chunk") {
                addErr(SceneValidationCode.unknownNode, "expected 'chunk' inside chunks", 0, child.span);
                continue;
            }
            SceneChunkDescriptor ch;
            if (child.args.length >= 2) {
                expectInt(child.args[0].value, "chunk.coordX", 0, child.args[0].span, ch.coordX);
                expectInt(child.args[1].value, "chunk.coordZ", 0, child.args[1].span, ch.coordZ);
            }
            foreach (ref const p; child.props) {
                switch (p.key) {
                    case "min":
                        expectFloat3(p.value, "chunk.min", 0, p.valueSpan, ch.bounds.min);
                        break;
                    case "max":
                        expectFloat3(p.value, "chunk.max", 0, p.valueSpan, ch.bounds.max);
                        break;
                    case "scene", "scenePath":
                        ch.scenePath = expectString(p.value, "chunk.scene", 0, p.valueSpan);
                        break;
                    case "navmesh", "navmeshPath":
                        ch.navmeshPath = expectString(p.value, "chunk.navmesh", 0, p.valueSpan);
                        break;
                    default:
                        addErr(SceneValidationCode.unknownProperty, "unknown property 'chunk." ~ p.key ~ "'", 0, p.span);
                        break;
                }
            }
            res.scene.chunkManifest.chunks ~= ch;
        }
    }

    // Value expectations
    string expectString(const ref KdlValue v, string ctx, uint eid, SourceSpan span) scope {
        if (v.kind != KdlValueKind.string_) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be a string", eid, span);
            return null;
        }
        return v.strVal;
    }

    string expectStringOrIdent(const ref KdlValue v, string ctx, uint eid, SourceSpan span) scope {
        if (v.kind != KdlValueKind.string_ && v.kind != KdlValueKind.ident) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be a string or identifier", eid, span);
            return null;
        }
        return v.strVal;
    }

    bool expectBool(const ref KdlValue v, string ctx, uint eid, SourceSpan span, ref bool outVal) scope {
        if (v.kind != KdlValueKind.bool_) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be true or false", eid, span);
            return false;
        }
        outVal = v.boolVal;
        return true;
    }

    bool expectInt(const ref KdlValue v, string ctx, uint eid, SourceSpan span, ref int outVal) scope {
        if (v.kind != KdlValueKind.int_) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be an integer", eid, span);
            return false;
        }
        outVal = cast(int) v.intVal;
        return true;
    }

    bool expectFloat(const ref KdlValue v, string ctx, uint eid, SourceSpan span, ref float outVal) scope {
        if (!v.isNumber()) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be a number", eid, span);
            return false;
        }
        outVal = v.asFloat();
        return true;
    }

    bool expectFloat3(const ref KdlValue v, string ctx, uint eid, SourceSpan span, ref float[3] outVal) scope {
        if (v.kind != KdlValueKind.tuple || v.tupleVals.length != 3) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be a 3-component tuple (x, y, z)", eid, span);
            return false;
        }
        outVal = [cast(float) v.tupleVals[0], cast(float) v.tupleVals[1], cast(float) v.tupleVals[2]];
        return true;
    }

    bool expectFloat4(const ref KdlValue v, string ctx, uint eid, SourceSpan span, ref float[4] outVal) scope {
        if (v.kind != KdlValueKind.tuple || v.tupleVals.length != 4) {
            addErr(SceneValidationCode.invalidType, ctx ~ " must be a 4-component tuple (x, y, z, w)", eid, span);
            return false;
        }
        outVal = [
            cast(float) v.tupleVals[0], cast(float) v.tupleVals[1],
            cast(float) v.tupleVals[2], cast(float) v.tupleVals[3],
        ];
        return true;
    }
}

private JSONValue kdlValueToJson(const ref KdlValue v) @trusted {
    final switch (v.kind) {
        case KdlValueKind.string_:
        case KdlValueKind.ident:
            return JSONValue(v.strVal);
        case KdlValueKind.int_:
            return JSONValue(v.intVal);
        case KdlValueKind.float_:
            return JSONValue(v.floatVal);
        case KdlValueKind.bool_:
            return JSONValue(v.boolVal);
        case KdlValueKind.tuple:
            JSONValue[] arr;
            foreach (d; v.tupleVals)
                arr ~= JSONValue(d);
            return JSONValue(arr);
    }
}

// ---------------------------------------------------------------------------
// SceneFile -> KDL Writer
// ---------------------------------------------------------------------------

/// Serialize a `SceneFile` to canonical `.dfscene` KDL text with defaults omitted.
string sceneToKdl(const SceneFile scene, string headerComment = "") {
    KdlDocument doc;

    KdlNode sceneNode;
    sceneNode.name = "scene";
    if (headerComment.length > 0)
        sceneNode.leadingComments ~= headerComment;
    if (scene.meta.name.length > 0)
        sceneNode.args ~= KdlArg(KdlValue.fromString(scene.meta.name));

    immutable defSettings = SceneSettingsData.init;
    if (scene.settings.iblPreset.length > 0 && scene.settings.iblPreset != defSettings.iblPreset)
        sceneNode.props ~= KdlProp("ibl", KdlValue.fromString(scene.settings.iblPreset));
    if (scene.settings.lightingPreset.length > 0)
        sceneNode.props ~= KdlProp("lighting", KdlValue.fromString(scene.settings.lightingPreset));
    if (scene.meta.units.length > 0 && scene.meta.units != "meters")
        sceneNode.props ~= KdlProp("units", KdlValue.fromString(scene.meta.units));
    if (scene.settings.gravity != defSettings.gravity)
        sceneNode.props ~= KdlProp("gravity", tuple3(scene.settings.gravity));
    if (scene.settings.hasFog)
        sceneNode.children ~= buildFogNode(scene.settings.fog);
    doc.nodes ~= sceneNode;

    if (scene.hasCellBounds) {
        KdlNode cb;
        cb.name = "cellBounds";
        cb.props ~= KdlProp("min", tuple3(scene.cellBounds.min));
        cb.props ~= KdlProp("max", tuple3(scene.cellBounds.max));
        doc.nodes ~= cb;
    }

    foreach (ref const link; scene.assetLinks) {
        KdlNode al;
        al.name = "assetLink";
        al.args ~= KdlArg(KdlValue.fromString(link.guid));
        immutable p = (link.path >= 0 && link.path < cast(int) scene.strings.length)
            ? scene.strings[link.path] : "";
        al.args ~= KdlArg(KdlValue.fromString(p));
        if (link.kind.length > 0 && link.kind != "model")
            al.props ~= KdlProp("kind", KdlValue.fromIdent(link.kind));
        doc.nodes ~= al;
    }

    if (scene.hasChunkManifest) {
        KdlNode chs;
        chs.name = "chunks";
        immutable defManifest = ChunkManifest.init;
        if (scene.chunkManifest.cellSize != defManifest.cellSize)
            chs.props ~= KdlProp("cellSize", KdlValue.fromFloat(scene.chunkManifest.cellSize));
        if (scene.chunkManifest.loadRadius != defManifest.loadRadius)
            chs.props ~= KdlProp("loadRadius", KdlValue.fromFloat(scene.chunkManifest.loadRadius));
        if (scene.chunkManifest.unloadRadius != defManifest.unloadRadius)
            chs.props ~= KdlProp("unloadRadius", KdlValue.fromFloat(scene.chunkManifest.unloadRadius));
        foreach (ref const ch; scene.chunkManifest.chunks) {
            KdlNode cn;
            cn.name = "chunk";
            cn.args ~= KdlArg(KdlValue.fromInt(ch.coordX));
            cn.args ~= KdlArg(KdlValue.fromInt(ch.coordZ));
            cn.props ~= KdlProp("min", tuple3(ch.bounds.min));
            cn.props ~= KdlProp("max", tuple3(ch.bounds.max));
            cn.props ~= KdlProp("scene", KdlValue.fromString(ch.scenePath));
            if (ch.navmeshPath.length > 0)
                cn.props ~= KdlProp("navmesh", KdlValue.fromString(ch.navmeshPath));
            chs.children ~= cn;
        }
        doc.nodes ~= chs;
    }

    // Build parent -> children map for hierarchical nesting (cycle-safe).
    bool[uint] validId;
    foreach (ref const e; scene.entities)
        validId[e.id] = true;

    size_t[][uint] childrenOf;
    size_t[] roots;
    foreach (i, ref const e; scene.entities) {
        if (e.parent != sceneNoParent && (e.parent in validId) && e.parent != e.id)
            childrenOf[e.parent] ~= i;
        else
            roots ~= i;
    }

    bool[] emitted = new bool[scene.entities.length];
    foreach (ri; roots)
        doc.nodes ~= buildEntityNode(scene, ri, childrenOf, emitted);
    // Fallback for any disconnected cycle nodes.
    foreach (i; 0 .. scene.entities.length) {
        if (!emitted[i])
            doc.nodes ~= buildEntityNode(scene, i, childrenOf, emitted, true);
    }

    return formatKdl(doc);
}

private KdlNode buildFogNode(const ref SceneFogData f) {
    KdlNode n;
    n.name = "fog";
    immutable def = SceneFogData.init;
    if (f.enabled != def.enabled)
        n.props ~= KdlProp("enabled", KdlValue.fromBool(f.enabled));
    if (f.color != def.color)
        n.props ~= KdlProp("color", tuple3(f.color));
    if (f.density != def.density)
        n.props ~= KdlProp("density", KdlValue.fromFloat(f.density));
    if (f.heightBase != def.heightBase)
        n.props ~= KdlProp("heightBase", KdlValue.fromFloat(f.heightBase));
    if (f.heightFalloff != def.heightFalloff)
        n.props ~= KdlProp("heightFalloff", KdlValue.fromFloat(f.heightFalloff));
    if (f.startDistance != def.startDistance)
        n.props ~= KdlProp("startDistance", KdlValue.fromFloat(f.startDistance));
    if (f.maxOpacity != def.maxOpacity)
        n.props ~= KdlProp("maxOpacity", KdlValue.fromFloat(f.maxOpacity));
    return n;
}

private KdlNode buildEntityNode(
    const ref SceneFile scene,
    size_t idx,
    ref size_t[][uint] childrenOf,
    bool[] emitted,
    bool emitExplicitParent = false
) {
    emitted[idx] = true;
    auto e = &scene.entities[idx];

    KdlNode n;
    n.name = "entity";
    if (e.hasName && e.name >= 0 && e.name < cast(int) scene.strings.length)
        n.args ~= KdlArg(KdlValue.fromString(scene.strings[e.name]));
    if (emitExplicitParent && e.parent != sceneNoParent)
        n.props ~= KdlProp("parent", KdlValue.fromInt(e.parent));

    immutable defXform = SceneTransformData.init;
    if (e.transform.pos != defXform.pos)
        n.props ~= KdlProp("pos", tuple3(e.transform.pos));

    immutable q = Quat(e.transform.rot[0], e.transform.rot[1], e.transform.rot[2], e.transform.rot[3]);
    if (!isIdentityQuat(q)) {
        immutable euler = q.toEulerYXZ();
        n.props ~= KdlProp("rot", tuple3([cleanZero(euler.x), cleanZero(euler.y), cleanZero(euler.z)]));
    }

    if (e.transform.scale != defXform.scale)
        n.props ~= KdlProp("scale", tuple3(e.transform.scale));

    if (e.hasVisual)
        n.children ~= buildVisualNode(scene, e.visual);
    if (e.hasMaterial)
        n.children ~= buildMaterialNode(e.material);
    if (e.hasPhysics)
        n.children ~= buildPhysicsNode(e.physics);
    if (e.hasLight)
        n.children ~= buildLightNode(e.light);
    foreach (ref const comp; e.customComponents)
        n.children ~= buildComponentNode(comp);

    if (auto kids = e.id in childrenOf) {
        foreach (ki; *kids) {
            if (!emitted[ki])
                n.children ~= buildEntityNode(scene, ki, childrenOf, emitted);
        }
    }
    return n;
}

private KdlNode buildVisualNode(const ref SceneFile scene, const ref SceneVisualData v) {
    KdlNode n;
    immutable def = SceneVisualData.init;
    if (v.hasAsset && v.asset >= 0 && v.asset < cast(int) scene.strings.length) {
        immutable uri = scene.strings[v.asset];
        ArchShapeSpec spec;
        string errMsg;
        if (parseArchShapeUri(uri, spec, errMsg)) {
            return buildArchShapeNode(spec);
        }
        n.name = "mesh";
        n.args ~= KdlArg(KdlValue.fromString(uri));
    } else if (v.hasKind && (v.kind == "cube" || v.kind == "sphere" || v.kind == "plane")) {
        n.name = v.kind;
    } else {
        n.name = "visual";
        if (v.hasKind)
            n.args ~= KdlArg(KdlValue.fromIdent(v.kind));
    }
    if (v.hasAssetGuid && v.assetGuid.length > 0)
        n.props ~= KdlProp("guid", KdlValue.fromString(v.assetGuid));
    if (v.hasHalfExtents && v.halfExtents != def.halfExtents)
        n.props ~= KdlProp("halfExtents", tuple3(v.halfExtents));
    return n;
}

private KdlNode buildArchShapeNode(in ArchShapeSpec spec) {
    KdlNode n;
    n.name = archShapeKindName(spec.kind);
    final switch (spec.kind) {
        case ArchShapeKind.beveledBox:
            n.props ~= KdlProp("size", tuple3([spec.size.x, spec.size.y, spec.size.z]));
            if (abs(spec.paramA - 0.03f) > 1e-4f)
                n.props ~= KdlProp("bevel", KdlValue.fromFloat(spec.paramA));
            break;
        case ArchShapeKind.ramp:
            n.props ~= KdlProp("width", KdlValue.fromFloat(spec.size.x));
            n.props ~= KdlProp("height", KdlValue.fromFloat(spec.size.y));
            n.props ~= KdlProp("length", KdlValue.fromFloat(spec.size.z));
            break;
        case ArchShapeKind.stairs:
            n.props ~= KdlProp("width", KdlValue.fromFloat(spec.size.x));
            n.props ~= KdlProp("height", KdlValue.fromFloat(spec.size.y));
            n.props ~= KdlProp("depth", KdlValue.fromFloat(spec.size.z));
            n.props ~= KdlProp("steps", KdlValue.fromInt(spec.count));
            break;
        case ArchShapeKind.pillar:
            n.props ~= KdlProp("radius", KdlValue.fromFloat(spec.size.x));
            n.props ~= KdlProp("height", KdlValue.fromFloat(spec.size.y));
            if (spec.count != 16)
                n.props ~= KdlProp("segments", KdlValue.fromInt(spec.count));
            if (abs(spec.size.z - 0.15f) > 1e-4f)
                n.props ~= KdlProp("capHeight", KdlValue.fromFloat(spec.size.z));
            break;
        case ArchShapeKind.arch:
            n.props ~= KdlProp("span", KdlValue.fromFloat(spec.size.x));
            n.props ~= KdlProp("height", KdlValue.fromFloat(spec.size.y));
            n.props ~= KdlProp("depth", KdlValue.fromFloat(spec.size.z));
            n.props ~= KdlProp("thickness", KdlValue.fromFloat(spec.paramA));
            if (spec.count != 12)
                n.props ~= KdlProp("segments", KdlValue.fromInt(spec.count));
            break;
        case ArchShapeKind.hollowRoom:
            n.props ~= KdlProp("innerSize", tuple3([spec.size.x, spec.size.y, spec.size.z]));
            n.props ~= KdlProp("wallThickness", KdlValue.fromFloat(spec.paramA));
            if (abs(spec.paramB - 1.4f) > 1e-4f)
                n.props ~= KdlProp("doorWidth", KdlValue.fromFloat(spec.paramB));
            if (abs(spec.paramC - 2.4f) > 1e-4f)
                n.props ~= KdlProp("doorHeight", KdlValue.fromFloat(spec.paramC));
            break;
    }
    return n;
}

private void applyMaterialParamsToData(const ref MaterialParams p, ref SceneMaterialData d) pure nothrow @nogc {
    d.baseColor = p.baseColor;
    d.baseWeight = p.baseWeight;
    d.baseMetalness = p.baseMetalness;
    d.baseDiffuseRoughness = p.baseDiffuseRoughness;
    d.specularWeight = p.specularWeight;
    d.specularRoughness = p.specularRoughness;
    d.specularColor = p.specularColor;
    d.specularIor = p.specularIor;
    d.specularAnisotropy = p.specularAnisotropy;
    d.anisotropyRotation = p.anisotropyRotation;
    d.coatWeight = p.coatWeight;
    d.coatColor = p.coatColor;
    d.coatRoughness = p.coatRoughness;
    d.coatIor = p.coatIor;
    d.coatDarkening = p.coatDarkening;
    d.fuzzWeight = p.fuzzWeight;
    d.fuzzColor = p.fuzzColor;
    d.fuzzRoughness = p.fuzzRoughness;
    d.thinFilmWeight = p.thinFilmWeight;
    d.thinFilmThickness = p.thinFilmThickness;
    d.thinFilmThicknessMin = p.thinFilmThicknessMin;
    d.thinFilmIor = p.thinFilmIor;
    d.emissionColor = p.emissionColor;
    d.emissionLuminance = p.emissionLuminance;
    d.geometryOpacity = p.geometryOpacity;
    d.transmissionColor = p.transmissionColor;
    d.transmissionWeight = p.transmissionWeight;
    d.transmissionDepth = p.transmissionDepth;
    d.transmissionDispersion = p.transmissionDispersion;
    d.transmissionThickness = p.transmissionThickness;
    d.subsurfaceWeight = p.subsurfaceWeight;
    d.subsurfaceColor = p.subsurfaceColor;
    d.subsurfaceRadius = p.subsurfaceRadius;
    d.subsurfaceRadiusScale = p.subsurfaceRadiusScale;
    d.subsurfaceAnisotropy = p.subsurfaceAnisotropy;
    d.flags = p.flags;
}

private KdlNode buildMaterialNode(const ref SceneMaterialData m) {
    KdlNode n;
    n.name = "material";
    SceneMaterialData def = SceneMaterialData.init;
    if (m.preset.length > 0) {
        n.props ~= KdlProp("preset", KdlValue.fromString(m.preset));
        MaterialParams mp;
        if (materialPresetByName(m.preset, mp))
            applyMaterialParamsToData(mp, def);
    }
    if (m.baseColor != def.baseColor) n.props ~= KdlProp("baseColor", tuple3(m.baseColor));
    if (m.baseWeight != def.baseWeight) n.props ~= KdlProp("baseWeight", KdlValue.fromFloat(m.baseWeight));
    if (m.baseMetalness != def.baseMetalness) n.props ~= KdlProp("baseMetalness", KdlValue.fromFloat(m.baseMetalness));
    if (m.baseDiffuseRoughness != def.baseDiffuseRoughness) n.props ~= KdlProp("baseDiffuseRoughness", KdlValue.fromFloat(m.baseDiffuseRoughness));
    if (m.specularWeight != def.specularWeight) n.props ~= KdlProp("specularWeight", KdlValue.fromFloat(m.specularWeight));
    if (m.specularRoughness != def.specularRoughness) n.props ~= KdlProp("specularRoughness", KdlValue.fromFloat(m.specularRoughness));
    if (m.specularColor != def.specularColor) n.props ~= KdlProp("specularColor", tuple3(m.specularColor));
    if (m.specularIor != def.specularIor) n.props ~= KdlProp("specularIor", KdlValue.fromFloat(m.specularIor));
    if (m.specularAnisotropy != def.specularAnisotropy) n.props ~= KdlProp("specularAnisotropy", KdlValue.fromFloat(m.specularAnisotropy));
    if (m.anisotropyRotation != def.anisotropyRotation) n.props ~= KdlProp("anisotropyRotation", KdlValue.fromFloat(m.anisotropyRotation));
    if (m.coatWeight != def.coatWeight) n.props ~= KdlProp("coatWeight", KdlValue.fromFloat(m.coatWeight));
    if (m.coatColor != def.coatColor) n.props ~= KdlProp("coatColor", tuple3(m.coatColor));
    if (m.coatRoughness != def.coatRoughness) n.props ~= KdlProp("coatRoughness", KdlValue.fromFloat(m.coatRoughness));
    if (m.coatIor != def.coatIor) n.props ~= KdlProp("coatIor", KdlValue.fromFloat(m.coatIor));
    if (m.coatDarkening != def.coatDarkening) n.props ~= KdlProp("coatDarkening", KdlValue.fromFloat(m.coatDarkening));
    if (m.fuzzWeight != def.fuzzWeight) n.props ~= KdlProp("fuzzWeight", KdlValue.fromFloat(m.fuzzWeight));
    if (m.fuzzColor != def.fuzzColor) n.props ~= KdlProp("fuzzColor", tuple3(m.fuzzColor));
    if (m.fuzzRoughness != def.fuzzRoughness) n.props ~= KdlProp("fuzzRoughness", KdlValue.fromFloat(m.fuzzRoughness));
    if (m.thinFilmWeight != def.thinFilmWeight) n.props ~= KdlProp("thinFilmWeight", KdlValue.fromFloat(m.thinFilmWeight));
    if (m.thinFilmThickness != def.thinFilmThickness) n.props ~= KdlProp("thinFilmThickness", KdlValue.fromFloat(m.thinFilmThickness));
    if (m.thinFilmThicknessMin != def.thinFilmThicknessMin) n.props ~= KdlProp("thinFilmThicknessMin", KdlValue.fromFloat(m.thinFilmThicknessMin));
    if (m.thinFilmIor != def.thinFilmIor) n.props ~= KdlProp("thinFilmIor", KdlValue.fromFloat(m.thinFilmIor));
    if (m.emissionColor != def.emissionColor) n.props ~= KdlProp("emissionColor", tuple3(m.emissionColor));
    if (m.emissionLuminance != def.emissionLuminance) n.props ~= KdlProp("emissionLuminance", KdlValue.fromFloat(m.emissionLuminance));
    if (m.geometryOpacity != def.geometryOpacity) n.props ~= KdlProp("geometryOpacity", KdlValue.fromFloat(m.geometryOpacity));
    if (m.transmissionColor != def.transmissionColor) n.props ~= KdlProp("transmissionColor", tuple3(m.transmissionColor));
    if (m.transmissionWeight != def.transmissionWeight) n.props ~= KdlProp("transmissionWeight", KdlValue.fromFloat(m.transmissionWeight));
    if (m.transmissionDepth != def.transmissionDepth) n.props ~= KdlProp("transmissionDepth", KdlValue.fromFloat(m.transmissionDepth));
    if (m.transmissionDispersion != def.transmissionDispersion) n.props ~= KdlProp("transmissionDispersion", KdlValue.fromFloat(m.transmissionDispersion));
    if (m.transmissionThickness != def.transmissionThickness) n.props ~= KdlProp("transmissionThickness", KdlValue.fromFloat(m.transmissionThickness));
    if (m.subsurfaceWeight != def.subsurfaceWeight) n.props ~= KdlProp("subsurfaceWeight", KdlValue.fromFloat(m.subsurfaceWeight));
    if (m.subsurfaceColor != def.subsurfaceColor) n.props ~= KdlProp("subsurfaceColor", tuple3(m.subsurfaceColor));
    if (m.subsurfaceRadius != def.subsurfaceRadius) n.props ~= KdlProp("subsurfaceRadius", KdlValue.fromFloat(m.subsurfaceRadius));
    if (m.subsurfaceRadiusScale != def.subsurfaceRadiusScale) n.props ~= KdlProp("subsurfaceRadiusScale", tuple3(m.subsurfaceRadiusScale));
    if (m.subsurfaceAnisotropy != def.subsurfaceAnisotropy) n.props ~= KdlProp("subsurfaceAnisotropy", KdlValue.fromFloat(m.subsurfaceAnisotropy));
    if (m.flags != def.flags) n.props ~= KdlProp("flags", KdlValue.fromInt(m.flags));
    return n;
}

private KdlNode buildPhysicsNode(const ref ScenePhysicsData p) {
    KdlNode n;
    n.name = "physics";
    immutable def = ScenePhysicsData.init;
    if (p.motion.length > 0 && p.motion != def.motion)
        n.args ~= KdlArg(KdlValue.fromIdent(p.motion));
    else if (p.shape != def.shape)
        n.args ~= KdlArg(KdlValue.fromIdent(p.motion.length ? p.motion : def.motion));
    if (p.shape.length > 0 && p.shape != def.shape)
        n.args ~= KdlArg(KdlValue.fromIdent(p.shape));
    if (p.enabled != def.enabled) n.props ~= KdlProp("enabled", KdlValue.fromBool(p.enabled));
    if (p.friction != def.friction) n.props ~= KdlProp("friction", KdlValue.fromFloat(p.friction));
    if (p.restitution != def.restitution) n.props ~= KdlProp("restitution", KdlValue.fromFloat(p.restitution));
    if (p.mass != def.mass) n.props ~= KdlProp("mass", KdlValue.fromFloat(p.mass));
    if (p.linearDamping != def.linearDamping) n.props ~= KdlProp("linearDamping", KdlValue.fromFloat(p.linearDamping));
    if (p.angularDamping != def.angularDamping) n.props ~= KdlProp("angularDamping", KdlValue.fromFloat(p.angularDamping));
    if (p.maxHullVertices != def.maxHullVertices) n.props ~= KdlProp("maxHullVertices", KdlValue.fromInt(p.maxHullVertices));
    return n;
}

private KdlNode buildLightNode(const ref SceneLightData l) {
    KdlNode n;
    n.name = "light";
    immutable def = SceneLightData.init;
    if (l.type.length > 0)
        n.args ~= KdlArg(KdlValue.fromIdent(l.type));
    if (l.color != def.color) n.props ~= KdlProp("color", tuple3(l.color));
    if (l.intensity != def.intensity) n.props ~= KdlProp("intensity", KdlValue.fromFloat(l.intensity));
    if (l.range != def.range) n.props ~= KdlProp("range", KdlValue.fromFloat(l.range));
    if (l.innerConeDeg != def.innerConeDeg) n.props ~= KdlProp("innerConeDeg", KdlValue.fromFloat(l.innerConeDeg));
    if (l.outerConeDeg != def.outerConeDeg) n.props ~= KdlProp("outerConeDeg", KdlValue.fromFloat(l.outerConeDeg));
    if (l.castShadows != def.castShadows) n.props ~= KdlProp("shadows", KdlValue.fromBool(l.castShadows));
    return n;
}

private KdlNode buildComponentNode(const ref SceneComponentData comp) @trusted {
    KdlNode n;
    n.name = "component";
    n.args ~= KdlArg(KdlValue.fromString(comp.typeName));
    if (comp.data.type == JSONType.object) {
        auto keys = comp.data.object.keys;
        keys.sort();
        foreach (k; keys) {
            KdlValue val;
            if (jsonToKdlValue(comp.data.object[k], val))
                n.props ~= KdlProp(k, val);
        }
    }
    return n;
}

private bool jsonToKdlValue(const ref JSONValue j, out KdlValue val) @trusted {
    switch (j.type) {
        case JSONType.string:
            val = KdlValue.fromString(j.str);
            return true;
        case JSONType.integer:
            val = KdlValue.fromInt(j.integer);
            return true;
        case JSONType.uinteger:
            val = KdlValue.fromInt(cast(long) j.uinteger);
            return true;
        case JSONType.float_:
            val = KdlValue.fromFloat(j.floating);
            return true;
        case JSONType.true_:
            val = KdlValue.fromBool(true);
            return true;
        case JSONType.false_:
            val = KdlValue.fromBool(false);
            return true;
        case JSONType.array:
            if (j.array.length >= 2 && j.array.length <= 4) {
                double[] ds;
                foreach (ref el; j.array) {
                    if (el.type == JSONType.float_) ds ~= el.floating;
                    else if (el.type == JSONType.integer) ds ~= cast(double) el.integer;
                    else if (el.type == JSONType.uinteger) ds ~= cast(double) el.uinteger;
                    else return false;
                }
                val = KdlValue.fromTuple(ds);
                return true;
            }
            return false;
        default:
            return false;
    }
}

private KdlValue tuple3(const float[3] v) pure nothrow {
    return KdlValue.fromTuple([cast(double) v[0], cast(double) v[1], cast(double) v[2]]);
}

private bool isIdentityQuat(Quat q) pure nothrow @nogc {
    return abs(q.x) < 1e-6f && abs(q.y) < 1e-6f && abs(q.z) < 1e-6f && abs(q.w - 1.0f) < 1e-6f;
}

private float cleanZero(float f) pure nothrow @nogc {
    return abs(f) < 1e-5f ? 0.0f : f;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("sceneKdl.roundTripAndValidationSpans") unittest {
    immutable kdl =
`scene "arena_01"

entity "Crate" pos=(3.5, 3.75, -1.5) rot=(-15, 130, 0) {
    mesh "assets/models/crate.asset.json"
    physics static triangleMesh restitution=0.1
}

entity "Box" pos=(0, 2, 0) {
    cube
    material preset="matte_white" specularRoughness=0.3
}

entity "Sun" pos=(0, 2, 0) {
    light directional intensity=2.5 shadows=true
}
`;

    auto parsed = parseSceneKdlWithSpans(kdl, "assets/scenes/arena_01.dfscene");
    assert(parsed.ok, parsed.parseErrors.length ? parsed.parseErrors[0].message : "");
    assert(parsed.scene.meta.name == "arena_01");
    assert(parsed.scene.entities.length == 3);
    assert(parsed.scene.entities[0].hasPhysics && parsed.scene.entities[0].physics.shape == "triangleMesh");
    assert(parsed.scene.entities[1].hasMaterial && parsed.scene.entities[1].material.preset == "matte_white");
    assert(parsed.scene.entities[2].hasLight && parsed.scene.entities[2].light.castShadows);

    immutable outKdl = sceneToKdl(parsed.scene);
    auto reparsed = parseSceneKdl(outKdl);
    assert(reparsed.entities.length == 3);
    foreach (i; 0 .. 4)
        assert(abs(reparsed.entities[0].transform.rot[i] - parsed.scene.entities[0].transform.rot[i]) < 1e-4f);

    // SourceSpan for Box.material.specularRoughness
    assert(2 in parsed.spans.entities);
    assert("material.specularRoughness" in parsed.spans.entities[2].propSpans);
    assert(parsed.spans.entities[2].propSpans["material.specularRoughness"].line == 10);
}

@("sceneKdl.nestedHierarchyAndConflicts") unittest {
    immutable nested =
`scene "hier"

entity "Root" pos=(1, 2, 3) {
    entity "Child" pos=(0, 1, 0) {
        cube
    }
}
`;
    auto sf = parseSceneKdl(nested);
    assert(sf.entities.length == 2);
    assert(sf.entities[0].id == 1 && sf.entities[0].parent == sceneNoParent);
    assert(sf.entities[1].id == 2 && sf.entities[1].parent == 1);

    // rot + quat conflict
    auto conflict = parseSceneKdlWithSpans("scene \"x\"\nentity \"a\" rot=(0,0,0) quat=(0,0,0,1)\n");
    assert(!conflict.ok);
    assert(conflict.parseErrors[0].code == SceneValidationCode.conflictingProperty);
    assert(conflict.parseErrors[0].span.line == 2);

    // unknown property
    auto unk = parseSceneKdlWithSpans("scene \"x\"\nentity \"a\" {\n    material roughnes=0.5\n}\n");
    assert(!unk.ok);
    assert(unk.parseErrors[0].code == SceneValidationCode.unknownProperty);
    assert(unk.parseErrors[0].span.line == 3);
}
