/// `game-engine.asset` — KDL reader/writer for model/primitive assets (`*.asset.kdl`).
///
/// Disk format holds render source paths, material slots, collision mesh source,
/// and optional baked convex-hull points. Geometry bytes stay in glTF/BMP; this
/// file only references them. GC is allowed (assets layer).
///
/// Load path (CPU): `loadAssetFile` / `parseAssetKdl` → `AssetFile`.
module engine.assets.asset_file;

import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.file : readText, write;
import std.math : isNaN;
import engine.scene.kdl;
import engine.scene.kdl_utils;

@safe:

enum string assetFormatId = "game-engine.asset";
enum int assetSchemaVersion = 2;

/// Top-level asset kind.
enum AssetKind : string {
    model = "model",
    primitive = "primitive",
}

/// Meta block.
struct AssetMeta {
    string name;
}

/// Generated primitive when `kind == primitive` (no glTF).
struct AssetPrimitiveDesc {
    string kind; /// e.g. "box", "sphere", "capsule", "cylinder"
    float[] dims;
}

/// Render block: glTF path and/or primitive generator.
struct AssetRender {
    string source; /// glTF path; empty means none
    bool hasPrimitive;
    AssetPrimitiveDesc primitive;
}

/// One material slot on disk (OpenPBR Surface v1.1; strings OK here, interned at load).
struct AssetMaterialSlot {
    float[3] baseColor = [1.0f, 1.0f, 1.0f];
    float    baseWeight = 1.0f;
    float    baseMetalness = 0.0f;
    float    baseDiffuseRoughness = 0.0f;
    float    specularWeight = 1.0f;
    float    specularRoughness = 0.5f;
    float[3] specularColor = [1.0f, 1.0f, 1.0f];
    float    specularIor = 1.5f;
    float    specularAnisotropy = 0.0f;
    float    coatWeight = 0.0f;
    float[3] coatColor = [1.0f, 1.0f, 1.0f];
    float    coatRoughness = 0.1f;
    float    coatIor = 1.6f;
    float    coatDarkening = 1.0f;
    float    fuzzWeight = 0.0f;
    float[3] fuzzColor = [1.0f, 1.0f, 1.0f];
    float    fuzzRoughness = 0.5f;
    float    thinFilmWeight = 0.0f;
    float    thinFilmThickness = 500.0f;
    float    thinFilmIor = 1.4f;
    float[3] emissionColor = [1.0f, 1.0f, 1.0f];
    float    emissionLuminance = 0.0f;
    float    geometryOpacity = 1.0f;
    float    anisotropyRotation = 0.0f;
    float    thinFilmThicknessMin = 300.0f;
    float[3] transmissionColor = [1.0f, 1.0f, 1.0f];
    float    transmissionWeight = 0.0f;
    float    transmissionDepth = 0.0f;
    float    transmissionDispersion = 0.0f;
    float    transmissionThickness = 0.0f;
    float    subsurfaceWeight = 0.0f;
    float[3] subsurfaceColor = [1.0f, 0.4f, 0.25f];
    float    subsurfaceRadius = 1.0f;
    float[3] subsurfaceRadiusScale = [1.0f, 0.35f, 0.15f];
    float    subsurfaceAnisotropy = 0.0f;
    string   albedo; /// texture path; empty = none
    uint     flags = 0;
}

/// Triangle-mesh collision source.
struct AssetTriangleMesh {
    string source; /// `"render"` or path to a dedicated mesh/glTF
}

/// Baked convex hull in object space.
struct AssetConvexHull {
    uint maxVertexCount = 64;
    float[3][] points;
}

/// One LOD in the shared index buffer. Absent `lods` means a single level.
struct AssetLod {
    uint indexOffset;
    uint indexCount;
    float error;
}

/// Generated collision stand-in. Does not replace `triangleMesh.source`.
struct AssetGeneratedCollision {
    bool present;
    float error;
    uint[] triangles;
    float[3][] hull;
}

/// Optional collision data.
struct AssetCollision {
    bool hasTriangleMesh;
    AssetTriangleMesh triangleMesh;
    bool hasConvexHull;
    AssetConvexHull convexHull;
    AssetGeneratedCollision generated;
}

/// Parsed `*.asset.kdl` (`game-engine.asset`).
struct AssetFile {
    AssetKind kind = AssetKind.model;
    AssetMeta meta;
    AssetRender render;
    AssetMaterialSlot[] materials;
    /// Empty means one LOD covering the render mesh.
    AssetLod[] lods;
    AssetCollision collision;

    string renderGltfPath() const pure nothrow @nogc {
        return render.source;
    }

    string collisionMeshPath() const pure nothrow {
        if (!collision.hasTriangleMesh)
            return null;
        if (collision.triangleMesh.source == "render")
            return render.source;
        return collision.triangleMesh.source;
    }

    const(float[3])[] hullPoints() const pure nothrow @nogc {
        if (!collision.hasConvexHull)
            return null;
        return collision.convexHull.points;
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Read and parse a `*.asset.kdl` from disk.
AssetFile loadAssetFile(string path) {
    return parseAssetKdl(readText(path));
}

/// Parse asset KDL text.
AssetFile parseAssetKdl(string text) {
    auto doc = parseKdl(text);
    enforce(doc.nodes.length == 1 && doc.nodes[0].name == "asset", "asset KDL must have a single top-level 'asset' node");
    const root = &doc.nodes[0];

    requireOnlyProps(*root, ["format", "version", "kind"], "asset root");
    requireOnlyChildren(*root, ["meta", "render", "materials", "lods", "collision"], "asset root");

    string fmt;
    enforce(tryPropStr(*root, "format", fmt), "asset missing 'format'");
    enforce(fmt == assetFormatId, "unsupported asset format '" ~ fmt ~ "' (expected " ~ assetFormatId ~ ")");

    long ver;
    enforce(tryPropInt(*root, "version", ver) && ver >= 1, "asset missing valid 'version'");

    AssetFile asset = parseAssetBody(*root);
    return migrateAsset(asset, cast(int) ver);
}

/// Write canonical KDL to disk.
void saveAssetFile(string path, const ref AssetFile asset) {
    write(path, assetToKdl(asset));
}

/// Serialize to canonical KDL.
string assetToKdl(const ref AssetFile asset) {
    KdlNode root = makeKdlNode("asset");
    addProp(root, "format", assetFormatId);
    addProp(root, "version", cast(long) assetSchemaVersion);
    addProp(root, "kind", cast(string) asset.kind);

    KdlNode metaNode = makeKdlNode("meta");
    addProp(metaNode, "name", asset.meta.name);
    root.children ~= metaNode;

    root.children ~= buildRenderNode(asset.render);

    if (asset.materials.length > 0) {
        KdlNode matsNode = makeKdlNode("materials");
        foreach (ref const m; asset.materials)
            matsNode.children ~= buildMaterialNode(m);
        root.children ~= matsNode;
    }

    if (asset.lods.length > 0) {
        KdlNode lodsNode = makeKdlNode("lods");
        foreach (ref const l; asset.lods) {
            KdlNode ln = makeKdlNode("lod");
            addProp(ln, "indexOffset", cast(long) l.indexOffset);
            addProp(ln, "indexCount", cast(long) l.indexCount);
            addProp(ln, "error", cast(double) l.error);
            lodsNode.children ~= ln;
        }
        root.children ~= lodsNode;
    }

    if (asset.collision.hasTriangleMesh || asset.collision.hasConvexHull || asset.collision.generated.present)
        root.children ~= buildCollisionNode(asset.collision);

    KdlDocument doc;
    doc.nodes = [root];
    return formatKdl(doc);
}

/// v1 assets have no `lods` and no generated collision payload.
AssetFile migrateAsset(AssetFile asset, int fromVersion) {
    enforce(fromVersion >= 1 && fromVersion <= assetSchemaVersion,
        "unsupported asset version " ~ fromVersion.to!string
            ~ " (supported 1.." ~ assetSchemaVersion.to!string ~ ")");
    return asset;
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

private AssetFile parseAssetBody(ref const KdlNode root) {
    AssetFile a;
    string kindStr;
    enforce(tryPropStr(root, "kind", kindStr), "asset missing 'kind'");
    if (kindStr == "model") a.kind = AssetKind.model;
    else if (kindStr == "primitive") a.kind = AssetKind.primitive;
    else enforce(false, "invalid asset kind '" ~ kindStr ~ "'");

    if (auto mn = findChild(root, "meta")) {
        requireOnlyProps(*mn, ["name"], "meta");
        tryPropStr(*mn, "name", a.meta.name);
    }

    if (auto rn = findChild(root, "render"))
        a.render = parseRender(*rn);

    if (auto matList = findChild(root, "materials")) {
        foreach (ref const ch; matList.children) {
            enforce(ch.name == "material", "unknown child '" ~ ch.name ~ "' in materials");
            a.materials ~= parseMaterialSlot(ch);
        }
    }

    if (auto lodList = findChild(root, "lods")) {
        foreach (ref const ch; lodList.children) {
            enforce(ch.name == "lod", "unknown child '" ~ ch.name ~ "' in lods");
            requireOnlyProps(ch, ["indexOffset", "indexCount", "error"], "lod");
            AssetLod l;
            long off, cnt;
            enforce(tryPropInt(ch, "indexOffset", off) && off >= 0, "lod missing valid 'indexOffset'");
            enforce(tryPropInt(ch, "indexCount", cnt) && cnt >= 0, "lod missing valid 'indexCount'");
            l.indexOffset = cast(uint) off;
            l.indexCount = cast(uint) cnt;
            enforce(tryPropFloat(ch, "error", l.error), "lod missing 'error'");
            a.lods ~= l;
        }
    }

    if (auto cn = findChild(root, "collision"))
        a.collision = parseCollision(*cn);

    return a;
}

private AssetRender parseRender(ref const KdlNode n) {
    requireOnlyProps(n, ["source"], "render");
    requireOnlyChildren(n, ["primitive"], "render");
    AssetRender r;
    tryPropStr(n, "source", r.source);
    if (auto pn = findChild(n, "primitive")) {
        r.hasPrimitive = true;
        r.primitive = parsePrimitive(*pn);
    }
    return r;
}

private AssetPrimitiveDesc parsePrimitive(ref const KdlNode n) {
    requireOnlyProps(n, ["kind", "dims"], "primitive");
    requireOnlyChildren(n, ["dims"], "primitive");
    AssetPrimitiveDesc p;
    enforce(tryPropStr(n, "kind", p.kind), "primitive missing 'kind'");
    if (auto dp = findProp(n, "dims")) {
        enforce(dp.value.kind == KdlValueKind.tuple, "primitive.dims must be a tuple");
        foreach (v; dp.value.tupleVals) p.dims ~= cast(float) v;
    } else if (auto dn = findChild(n, "dims")) {
        foreach (ref const a; dn.args) {
            enforce(a.value.isNumber(), "primitive.dims must be numbers");
            p.dims ~= a.value.asFloat();
        }
    }
    return p;
}

private AssetMaterialSlot parseMaterialSlot(ref const KdlNode n) {
    AssetMaterialSlot m;
    foreach (ref const p; n.props) {
        switch (p.key) {
            case "baseColor": m.baseColor = expectTuple3(p.value, "baseColor"); break;
            case "baseWeight": m.baseWeight = expectNum(p.value, "baseWeight"); break;
            case "baseMetalness": m.baseMetalness = expectNum(p.value, "baseMetalness"); break;
            case "baseDiffuseRoughness": m.baseDiffuseRoughness = expectNum(p.value, "baseDiffuseRoughness"); break;
            case "specularWeight": m.specularWeight = expectNum(p.value, "specularWeight"); break;
            case "specularRoughness": m.specularRoughness = expectNum(p.value, "specularRoughness"); break;
            case "specularColor": m.specularColor = expectTuple3(p.value, "specularColor"); break;
            case "specularIor": m.specularIor = expectNum(p.value, "specularIor"); break;
            case "specularAnisotropy": m.specularAnisotropy = expectNum(p.value, "specularAnisotropy"); break;
            case "coatWeight": m.coatWeight = expectNum(p.value, "coatWeight"); break;
            case "coatColor": m.coatColor = expectTuple3(p.value, "coatColor"); break;
            case "coatRoughness": m.coatRoughness = expectNum(p.value, "coatRoughness"); break;
            case "coatIor": m.coatIor = expectNum(p.value, "coatIor"); break;
            case "coatDarkening": m.coatDarkening = expectNum(p.value, "coatDarkening"); break;
            case "fuzzWeight": m.fuzzWeight = expectNum(p.value, "fuzzWeight"); break;
            case "fuzzColor": m.coatColor = m.coatColor, m.fuzzColor = expectTuple3(p.value, "fuzzColor"); break;
            case "fuzzRoughness": m.fuzzRoughness = expectNum(p.value, "fuzzRoughness"); break;
            case "thinFilmWeight": m.thinFilmWeight = expectNum(p.value, "thinFilmWeight"); break;
            case "thinFilmThickness": m.thinFilmThickness = expectNum(p.value, "thinFilmThickness"); break;
            case "thinFilmIor": m.thinFilmIor = expectNum(p.value, "thinFilmIor"); break;
            case "emissionColor": m.emissionColor = expectTuple3(p.value, "emissionColor"); break;
            case "emissionLuminance": m.emissionLuminance = expectNum(p.value, "emissionLuminance"); break;
            case "geometryOpacity": m.geometryOpacity = expectNum(p.value, "geometryOpacity"); break;
            case "anisotropyRotation": m.anisotropyRotation = expectNum(p.value, "anisotropyRotation"); break;
            case "thinFilmThicknessMin": m.thinFilmThicknessMin = expectNum(p.value, "thinFilmThicknessMin"); break;
            case "transmissionColor": m.transmissionColor = expectTuple3(p.value, "transmissionColor"); break;
            case "transmissionWeight": m.transmissionWeight = expectNum(p.value, "transmissionWeight"); break;
            case "transmissionDepth": m.transmissionDepth = expectNum(p.value, "transmissionDepth"); break;
            case "transmissionDispersion": m.transmissionDispersion = expectNum(p.value, "transmissionDispersion"); break;
            case "transmissionThickness": m.transmissionThickness = expectNum(p.value, "transmissionThickness"); break;
            case "subsurfaceWeight": m.subsurfaceWeight = expectNum(p.value, "subsurfaceWeight"); break;
            case "subsurfaceColor": m.subsurfaceColor = expectTuple3(p.value, "subsurfaceColor"); break;
            case "subsurfaceRadius": m.subsurfaceRadius = expectNum(p.value, "subsurfaceRadius"); break;
            case "subsurfaceRadiusScale": m.subsurfaceRadiusScale = expectTuple3(p.value, "subsurfaceRadiusScale"); break;
            case "subsurfaceAnisotropy": m.subsurfaceAnisotropy = expectNum(p.value, "subsurfaceAnisotropy"); break;
            case "albedo":
                enforce(p.value.kind == KdlValueKind.string_, "material.albedo must be a string");
                m.albedo = p.value.strVal;
                break;
            case "flags":
                enforce(p.value.kind == KdlValueKind.int_ && p.value.intVal >= 0, "material.flags must be uint");
                m.flags = cast(uint) p.value.intVal;
                break;
            default:
                enforce(false, "unknown material property '" ~ p.key ~ "'");
        }
    }
    return m;
}

private AssetCollision parseCollision(ref const KdlNode n) {
    requireOnlyChildren(n, ["triangleMesh", "convexHull", "generated"], "collision");
    AssetCollision c;
    if (auto tm = findChild(n, "triangleMesh")) {
        requireOnlyProps(*tm, ["source"], "triangleMesh");
        c.hasTriangleMesh = true;
        enforce(tryPropStr(*tm, "source", c.triangleMesh.source), "triangleMesh missing 'source'");
    }
    if (auto ch = findChild(n, "convexHull")) {
        requireOnlyProps(*ch, ["maxVertexCount"], "convexHull");
        c.hasConvexHull = true;
        long mv;
        if (tryPropInt(*ch, "maxVertexCount", mv))
            c.convexHull.maxVertexCount = cast(uint) mv;
        foreach (ref const pt; ch.children) {
            enforce(pt.name == "point", "unknown child '" ~ pt.name ~ "' in convexHull");
            c.convexHull.points ~= parsePointNode(pt);
        }
    }
    if (auto gen = findChild(n, "generated")) {
        requireOnlyProps(*gen, ["error"], "generated");
        requireOnlyChildren(*gen, ["triangles", "hull"], "generated");
        c.generated.present = true;
        enforce(tryPropFloat(*gen, "error", c.generated.error), "generated missing 'error'");
        if (auto tri = findChild(*gen, "triangles")) {
            foreach (ref const a; tri.args) {
                enforce(a.value.kind == KdlValueKind.int_ && a.value.intVal >= 0, "triangles must be uints");
                c.generated.triangles ~= cast(uint) a.value.intVal;
            }
        }
        if (auto hl = findChild(*gen, "hull")) {
            foreach (ref const pt; hl.children) {
                enforce(pt.name == "point", "unknown child '" ~ pt.name ~ "' in generated.hull");
                c.generated.hull ~= parsePointNode(pt);
            }
        }
    }
    return c;
}

private float[3] parsePointNode(ref const KdlNode pt) {
    if (pt.args.length == 1 && pt.args[0].value.kind == KdlValueKind.tuple)
        return expectTuple3(pt.args[0].value, "point");
    enforce(pt.args.length == 3, "point must have a 3-tuple or 3 numeric args");
    float[3] v;
    foreach (i; 0 .. 3) v[i] = expectNum(pt.args[i].value, "point");
    return v;
}

// ---------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------

private KdlNode buildRenderNode(const ref AssetRender r) {
    KdlNode n = makeKdlNode("render");
    if (r.source.length > 0) addProp(n, "source", r.source);
    if (r.hasPrimitive) {
        KdlNode pn = makeKdlNode("primitive");
        addProp(pn, "kind", r.primitive.kind);
        if (r.primitive.dims.length >= 2 && r.primitive.dims.length <= 4) {
            addPropTuple(pn, "dims", r.primitive.dims);
        } else if (r.primitive.dims.length > 0) {
            KdlNode dn = makeKdlNode("dims");
            foreach (d; r.primitive.dims) addArg(dn, cast(double) d);
            pn.children ~= dn;
        }
        n.children ~= pn;
    }
    return n;
}

private KdlNode buildMaterialNode(const ref AssetMaterialSlot m) {
    AssetMaterialSlot def;
    KdlNode n = makeKdlNode("material");
    addPropTuple(n, "baseColor", m.baseColor[]);
    if (m.baseWeight != def.baseWeight) addProp(n, "baseWeight", cast(double) m.baseWeight);
    addProp(n, "baseMetalness", cast(double) m.baseMetalness);
    if (m.baseDiffuseRoughness != def.baseDiffuseRoughness) addProp(n, "baseDiffuseRoughness", cast(double) m.baseDiffuseRoughness);
    if (m.specularWeight != def.specularWeight) addProp(n, "specularWeight", cast(double) m.specularWeight);
    addProp(n, "specularRoughness", cast(double) m.specularRoughness);
    if (m.specularColor != def.specularColor) addPropTuple(n, "specularColor", m.specularColor[]);
    if (m.specularIor != def.specularIor) addProp(n, "specularIor", cast(double) m.specularIor);
    if (m.specularAnisotropy != def.specularAnisotropy) addProp(n, "specularAnisotropy", cast(double) m.specularAnisotropy);
    if (m.anisotropyRotation != def.anisotropyRotation) addProp(n, "anisotropyRotation", cast(double) m.anisotropyRotation);
    if (m.coatWeight != def.coatWeight) addProp(n, "coatWeight", cast(double) m.coatWeight);
    if (m.coatColor != def.coatColor) addPropTuple(n, "coatColor", m.coatColor[]);
    if (m.coatRoughness != def.coatRoughness) addProp(n, "coatRoughness", cast(double) m.coatRoughness);
    if (m.coatIor != def.coatIor) addProp(n, "coatIor", cast(double) m.coatIor);
    if (m.coatDarkening != def.coatDarkening) addProp(n, "coatDarkening", cast(double) m.coatDarkening);
    if (m.fuzzWeight != def.fuzzWeight) addProp(n, "fuzzWeight", cast(double) m.fuzzWeight);
    if (m.fuzzColor != def.fuzzColor) addPropTuple(n, "fuzzColor", m.fuzzColor[]);
    if (m.fuzzRoughness != def.fuzzRoughness) addProp(n, "fuzzRoughness", cast(double) m.fuzzRoughness);
    if (m.thinFilmWeight != def.thinFilmWeight) addProp(n, "thinFilmWeight", cast(double) m.thinFilmWeight);
    if (m.thinFilmThickness != def.thinFilmThickness) addProp(n, "thinFilmThickness", cast(double) m.thinFilmThickness);
    if (m.thinFilmThicknessMin != def.thinFilmThicknessMin) addProp(n, "thinFilmThicknessMin", cast(double) m.thinFilmThicknessMin);
    if (m.thinFilmIor != def.thinFilmIor) addProp(n, "thinFilmIor", cast(double) m.thinFilmIor);
    if (m.emissionColor != def.emissionColor) addPropTuple(n, "emissionColor", m.emissionColor[]);
    if (m.emissionLuminance != def.emissionLuminance) addProp(n, "emissionLuminance", cast(double) m.emissionLuminance);
    if (m.geometryOpacity != def.geometryOpacity) addProp(n, "geometryOpacity", cast(double) m.geometryOpacity);
    if (m.transmissionColor != def.transmissionColor) addPropTuple(n, "transmissionColor", m.transmissionColor[]);
    if (m.transmissionWeight != def.transmissionWeight) addProp(n, "transmissionWeight", cast(double) m.transmissionWeight);
    if (m.transmissionDepth != def.transmissionDepth) addProp(n, "transmissionDepth", cast(double) m.transmissionDepth);
    if (m.transmissionDispersion != def.transmissionDispersion) addProp(n, "transmissionDispersion", cast(double) m.transmissionDispersion);
    if (m.transmissionThickness != def.transmissionThickness) addProp(n, "transmissionThickness", cast(double) m.transmissionThickness);
    if (m.subsurfaceWeight != def.subsurfaceWeight) addProp(n, "subsurfaceWeight", cast(double) m.subsurfaceWeight);
    if (m.subsurfaceColor != def.subsurfaceColor) addPropTuple(n, "subsurfaceColor", m.subsurfaceColor[]);
    if (m.subsurfaceRadius != def.subsurfaceRadius) addProp(n, "subsurfaceRadius", cast(double) m.subsurfaceRadius);
    if (m.subsurfaceRadiusScale != def.subsurfaceRadiusScale) addPropTuple(n, "subsurfaceRadiusScale", m.subsurfaceRadiusScale[]);
    if (m.subsurfaceAnisotropy != def.subsurfaceAnisotropy) addProp(n, "subsurfaceAnisotropy", cast(double) m.subsurfaceAnisotropy);
    if (m.albedo.length > 0) addProp(n, "albedo", m.albedo);
    if (m.flags != 0) addProp(n, "flags", cast(long) m.flags);
    return n;
}

private KdlNode buildCollisionNode(const ref AssetCollision c) {
    KdlNode n = makeKdlNode("collision");
    if (c.hasTriangleMesh) {
        KdlNode tm = makeKdlNode("triangleMesh");
        addProp(tm, "source", c.triangleMesh.source);
        n.children ~= tm;
    }
    if (c.hasConvexHull) {
        KdlNode ch = makeKdlNode("convexHull");
        addProp(ch, "maxVertexCount", cast(long) c.convexHull.maxVertexCount);
        foreach (pt; c.convexHull.points) {
            KdlNode pn = makeKdlNode("point");
            addArgTuple(pn, pt[]);
            ch.children ~= pn;
        }
        n.children ~= ch;
    }
    if (c.generated.present) {
        KdlNode gen = makeKdlNode("generated");
        addProp(gen, "error", cast(double) c.generated.error);
        KdlNode tri = makeKdlNode("triangles");
        foreach (t; c.generated.triangles) addArg(tri, cast(long) t);
        gen.children ~= tri;
        KdlNode hl = makeKdlNode("hull");
        foreach (pt; c.generated.hull) {
            KdlNode pn = makeKdlNode("point");
            addArgTuple(pn, pt[]);
            hl.children ~= pn;
        }
        gen.children ~= hl;
        n.children ~= gen;
    }
    return n;
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

private void requireOnlyProps(ref const KdlNode n, const(string)[] allowed, string ctx) {
    foreach (ref const p; n.props)
        enforce(allowed.canFind(p.key), "unknown property '" ~ p.key ~ "' in " ~ ctx);
}

private void requireOnlyChildren(ref const KdlNode n, const(string)[] allowed, string ctx) {
    foreach (ref const c; n.children)
        enforce(allowed.canFind(c.name), "unknown child '" ~ c.name ~ "' in " ~ ctx);
}

private float expectNum(ref const KdlValue v, string ctx) {
    enforce(v.isNumber(), ctx ~ " must be a number");
    return v.asFloat();
}

private float[3] expectTuple3(ref const KdlValue v, string ctx) {
    enforce(v.kind == KdlValueKind.tuple && v.tupleVals.length == 3, ctx ~ " must be (x, y, z)");
    return [cast(float) v.tupleVals[0], cast(float) v.tupleVals[1], cast(float) v.tupleVals[2]];
}

// ---------------------------------------------------------------------------
// Golden tests
// ---------------------------------------------------------------------------

/// Golden + unknown-field checks (also invoked from `dub run --config=test-asset`).
void runAssetFileGoldenTests() {
    enum golden = q{
asset format="game-engine.asset" version=2 kind="model" {
    meta name="crate"
    render source="assets/models/pbr_cube.gltf"
    materials {
        material baseColor=(1, 1, 1) baseMetalness=0 specularRoughness=0.5 albedo="assets/models/pbr_cube_albedo.bmp"
    }
    collision {
        triangleMesh source="render"
        convexHull maxVertexCount=64 {
            point (-0.5, -0.5, -0.5)
            point (0.5, -0.5, -0.5)
            point (0.5, 0.5, -0.5)
            point (-0.5, 0.5, -0.5)
            point (-0.5, -0.5, 0.5)
            point (0.5, -0.5, 0.5)
            point (0.5, 0.5, 0.5)
            point (-0.5, 0.5, 0.5)
        }
    }
}
};

    auto a = parseAssetKdl(golden);
    assert(a.kind == AssetKind.model);
    assert(a.meta.name == "crate");
    assert(a.render.source == "assets/models/pbr_cube.gltf");
    assert(!a.render.hasPrimitive);
    assert(a.materials.length == 1);
    assert(a.materials[0].specularRoughness == 0.5f);
    assert(a.materials[0].albedo == "assets/models/pbr_cube_albedo.bmp");
    assert(a.collision.hasTriangleMesh);
    assert(a.collisionMeshPath() == "assets/models/pbr_cube.gltf");
    assert(a.hullPoints().length == 8);
    assert(a.hullPoints()[0] == cast(float[3])[-0.5f, -0.5f, -0.5f]);

    immutable written = assetToKdl(a);
    auto b = parseAssetKdl(written);
    assert(assetToKdl(b) == written);

    bool threw;
    try {
        parseAssetKdl(`asset format="game-engine.asset" version=1 kind="model" extra=1 { meta name="x"; render; }`);
    } catch (Exception) {
        threw = true;
    }
    assert(threw, "unknown root field must error");

    AssetFile prim;
    prim.kind = AssetKind.primitive;
    prim.meta.name = "box1";
    prim.render.hasPrimitive = true;
    prim.render.primitive.kind = "box";
    prim.render.primitive.dims = [1f, 2f, 3f];
    AssetMaterialSlot mat;
    mat.baseColor = [1f, 0f, 0f];
    mat.specularRoughness = 1f;
    mat.specularIor = 1.6f;
    mat.coatWeight = 0.8f;
    mat.fuzzWeight = 0.4f;
    prim.materials ~= mat;
    prim.collision.hasTriangleMesh = true;
    prim.collision.triangleMesh.source = "render";

    auto p = parseAssetKdl(assetToKdl(prim));
    assert(p.kind == AssetKind.primitive);
    assert(p.render.primitive.dims == [1f, 2f, 3f]);
    assert(p.materials[0].coatWeight == 0.8f);

    AssetFile lodAsset;
    lodAsset.meta.name = "lod";
    lodAsset.render.source = "m.gltf";
    lodAsset.lods = [AssetLod(0, 12, 0f), AssetLod(12, 6, 0.02f)];
    lodAsset.collision.hasTriangleMesh = true;
    lodAsset.collision.triangleMesh.source = "render";
    lodAsset.collision.generated.present = true;
    lodAsset.collision.generated.error = 0.05f;
    lodAsset.collision.generated.triangles = [0u, 1u, 2u];
    lodAsset.collision.generated.hull = [[0f, 0f, 0f], [1f, 0f, 0f]];
    auto lod = parseAssetKdl(assetToKdl(lodAsset));
    assert(lod.lods.length == 2);
    assert(lod.collision.generated.triangles == [0u, 1u, 2u]);
    assert(lod.collision.generated.hull.length == 2);
}
