/**
 * `*.splines.kdl` — road, traffic and river paths for a world.
 *
 * ---
 * splines format="game-engine.splines" version=1 {
 *     spline "main_road" role="road" kind="catmullRom" closed=false alpha=0.5 width=8 lanes=2 speedLimit=13.9 {
 *         point (0, 0, 0)
 *         point (120, 2, 40)
 *         point (260, 4, 40)
 *     }
 * }
 * ---
 *
 * `kind` is `catmullRom` (default) or `bezier` (control points
 * `P0, C0, C1, P1, ...`); see `engine.math.spline`. `role` is free-form
 * (`road`, `traffic`, `river`, `rail`, ...). Unknown keys are rejected so typos
 * surface early. A root `*.dfscene` references the file through an
 * `assetLinks` entry with `kind="splines"`; `tools/blender_export_scene.py`
 * writes both.
 *
 * Load time only (allocates). Every curve is baked (`Spline3.rebuild`) on
 * load, so the returned paths are ready for `@nogc` queries.
 */
module engine.scene.splines;

import std.algorithm : canFind;
import std.exception : enforce;
import engine.math.spline : Spline3, SplineHit, SplineKind;
import engine.core.strings : StringId, StringTable;
import engine.math.vec : Vec3;
import engine.scene.kdl;
import engine.scene.kdl_utils;
import engine.scene.scene_file : SceneFile;

@safe:

enum splineSetFormatId = "game-engine.splines";
enum splineSetVersion = 1;
/// `SceneAssetLink.kind` naming a spline set.
enum splineAssetLinkKind = "splines";

struct SplinePath {
    StringId name;
    StringId role;
    float width = 8.0f;
    uint lanes = 2;
    float speedLimit = 0;
    Spline3 curve;
}

struct SplineSet {
    SplinePath[] paths;
    StringTable strings;

    const(char)[] text(StringId id) const nothrow @nogc { return strings.get(id); }

    inout(SplinePath)* find(scope const(char)[] name) inout return @trusted {
        immutable id = strings.lookup(name);
        if (id.isNull) return null;
        foreach (ref p; paths) if (p.name == id) return &p;
        return null;
    }

    size_t countRole(scope const(char)[] role) const {
        immutable id = strings.lookup(role);
        if (id.isNull) return 0;
        size_t n;
        foreach (ref p; paths) if (p.role == id) n++;
        return n;
    }

    ptrdiff_t closest(Vec3 pos, out SplineHit hit, StringId role = StringId.init) const nothrow @nogc {
        ptrdiff_t best = -1;
        foreach (i, ref p; paths) {
            if (!role.isNull && p.role != role) continue;
            immutable h = p.curve.closestPoint(pos);
            if (best < 0 || h.separation < hit.separation) {
                hit = h;
                best = cast(ptrdiff_t) i;
            }
        }
        return best;
    }

    ptrdiff_t closest(Vec3 pos, out SplineHit hit, scope const(char)[] role) const {
        if (role.length == 0) return closest(pos, hit);
        immutable id = strings.lookup(role);
        if (id.isNull) return -1;
        return closest(pos, hit, id);
    }
}

/// Read and parse a `*.splines.kdl` file from the mounted GEPK pak or disk.
SplineSet loadSplineSetFile(string path) @trusted {
    version (NoAssetPak) {
        import std.file : readText;
        return parseSplineSetKdl(readText(path));
    } else {
        import engine.assets.pak : readAssetBytes;
        ubyte[] bytes;
        enforce(readAssetBytes(path, bytes), "splines: file not found: " ~ path);
        return parseSplineSetKdl(cast(string) bytes);
    }
}

/// Parse spline-set KDL text and bake every curve.
SplineSet parseSplineSetKdl(string text, uint samplesPerSegment = 32) @trusted {
    auto doc = parseKdl(text);
    enforce(doc.nodes.length == 1 && doc.nodes[0].name == "splines",
        "splines: root must be a single 'splines' node");
    const root = &doc.nodes[0];
    foreach (ref const p; root.props)
        enforce(["format", "version"].canFind(p.key), "splines root: unknown key '" ~ p.key ~ "'");

    string fmt;
    enforce(tryPropStr(*root, "format", fmt) && fmt == splineSetFormatId,
        "splines: format must be '" ~ splineSetFormatId ~ "'");
    long ver;
    enforce(tryPropInt(*root, "version", ver) && ver >= 1 && ver <= splineSetVersion,
        "splines: unsupported version");

    SplineSet set;
    foreach (ref const item; root.children) {
        enforce(item.name == "spline", "splines: unknown child node '" ~ item.name ~ "'");
        foreach (ref const p; item.props)
            enforce(["name", "role", "kind", "closed", "alpha", "width", "lanes", "speedLimit"].canFind(p.key),
                "splines[]: unknown key '" ~ p.key ~ "'");

        SplinePath p;
        string pathName;
        if (item.args.length >= 1 && (item.args[0].value.kind == KdlValueKind.string_
                || item.args[0].value.kind == KdlValueKind.ident)) {
            pathName = item.args[0].value.strVal;
        } else {
            enforce(tryPropStr(item, "name", pathName), "splines[]: 'name' must be a string");
        }
        p.name = set.strings.intern(pathName);

        string role = "road";
        if (auto rp = findProp(item, "role")) {
            enforce(rp.value.kind == KdlValueKind.string_ || rp.value.kind == KdlValueKind.ident,
                "splines[].role must be a string");
            role = rp.value.strVal;
        }
        p.role = set.strings.intern(role);

        if (auto kp = findProp(item, "kind")) {
            enforce(kp.value.kind == KdlValueKind.string_ || kp.value.kind == KdlValueKind.ident,
                "splines[].kind must be a string");
            immutable k = kp.value.strVal;
            if (k == "catmullRom") p.curve.kind = SplineKind.catmullRom;
            else if (k == "bezier") p.curve.kind = SplineKind.bezier;
            else enforce(false, "splines[].kind must be 'catmullRom' or 'bezier', got '" ~ k ~ "'");
        }
        if (auto cp = findProp(item, "closed")) {
            enforce(cp.value.kind == KdlValueKind.bool_, "splines[].closed must be a boolean");
            p.curve.closed = cp.value.boolVal;
        }
        if (auto ap = findProp(item, "alpha")) {
            enforce(ap.value.isNumber(), "splines[].alpha must be a number");
            p.curve.alpha = ap.value.asFloat();
        }
        if (auto wp = findProp(item, "width")) {
            enforce(wp.value.isNumber(), "splines[].width must be a number");
            p.width = wp.value.asFloat();
        }
        if (auto lp = findProp(item, "lanes")) {
            enforce(lp.value.kind == KdlValueKind.int_ && lp.value.intVal >= 0,
                "splines[].lanes must be a non-negative integer");
            p.lanes = cast(uint) lp.value.intVal;
        }
        if (auto sp = findProp(item, "speedLimit")) {
            enforce(sp.value.isNumber(), "splines[].speedLimit must be a number");
            p.speedLimit = sp.value.asFloat();
        }

        foreach (ref const ch; item.children) {
            enforce(ch.name == "point", "splines[]: unknown child '" ~ ch.name ~ "'");
            if (ch.args.length == 1 && ch.args[0].value.kind == KdlValueKind.tuple
                    && ch.args[0].value.tupleVals.length == 3) {
                auto tv = ch.args[0].value.tupleVals;
                p.curve.points ~= Vec3(cast(float) tv[0], cast(float) tv[1], cast(float) tv[2]);
            } else if (ch.args.length == 3 && ch.args[0].value.isNumber()
                    && ch.args[1].value.isNumber() && ch.args[2].value.isNumber()) {
                p.curve.points ~= Vec3(ch.args[0].value.asFloat(), ch.args[1].value.asFloat(), ch.args[2].value.asFloat());
            } else {
                enforce(false, "splines[].point must be (x, y, z)");
            }
        }
        enforce(p.curve.segmentCount > 0,
            "splines[]: '" ~ pathName ~ "' has too few points for its kind");
        p.curve.rebuild(samplesPerSegment);
        set.paths ~= p;
    }
    return set;
}

/// Serialize `set` to canonical KDL (inverse of `parseSplineSetKdl`).
string splineSetToKdl(ref const SplineSet set) @trusted {
    KdlNode root = makeKdlNode("splines");
    addProp(root, "format", splineSetFormatId);
    addProp(root, "version", cast(long) splineSetVersion);

    foreach (ref p; set.paths) {
        KdlNode sn = makeKdlNode("spline");
        addArg(sn, set.text(p.name).idup);
        addProp(sn, "role", set.text(p.role).idup);
        addProp(sn, "kind", p.curve.kind == SplineKind.bezier ? "bezier" : "catmullRom");
        addProp(sn, "closed", p.curve.closed);
        addProp(sn, "alpha", cast(double) p.curve.alpha);
        addProp(sn, "width", cast(double) p.width);
        addProp(sn, "lanes", cast(long) p.lanes);
        addProp(sn, "speedLimit", cast(double) p.speedLimit);
        foreach (v; p.curve.points) {
            KdlNode pt = makeKdlNode("point");
            addArgTuple(pt, [v.x, v.y, v.z]);
            sn.children ~= pt;
        }
        root.children ~= sn;
    }

    KdlDocument doc;
    doc.nodes = [root];
    return formatKdl(doc);
}

/// Path of the first `assetLinks` entry of kind `splines` in `scene`, or null.
string sceneSplineSetPath(ref const SceneFile scene) {
    foreach (ref l; scene.assetLinks)
        if (l.kind == splineAssetLinkKind && l.path >= 0 && l.path < cast(int) scene.strings.length)
            return scene.strings[l.path];
    return null;
}

@("splines.parseRoundTripAndQuery") unittest {
    immutable text = q{
splines format="game-engine.splines" version=1 {
    spline "main_road" role="road" width=10 lanes=4 speedLimit=22.2 {
        point (0, 0, 0)
        point (100, 0, 0)
        point (200, 0, 0)
    }
    spline "loop" role="traffic" kind="bezier" closed=true {
        point (0, 0, 50)
        point (10, 0, 50)
        point (20, 0, 60)
        point (20, 0, 70)
        point (20, 0, 80)
        point (10, 0, 90)
    }
}
};
    auto set = parseSplineSetKdl(text);
    assert(set.paths.length == 2);
    auto road = set.find("main_road");
    assert(road !is null && road.lanes == 4 && road.width == 10);
    assert(road.curve.baked && road.curve.length > 199 && road.curve.length < 201);
    assert(set.find("loop").curve.closed && set.find("loop").curve.kind == SplineKind.bezier);
    assert(set.countRole("road") == 1 && set.countRole("traffic") == 1);

    SplineHit hit;
    assert(set.closest(Vec3(150, 0, 3), hit, "road") == 0);
    assert(hit.distance > 149 && hit.distance < 151);

    auto again = parseSplineSetKdl(splineSetToKdl(set));
    assert(again.paths.length == 2 && again.paths[1].curve.points == set.paths[1].curve.points);
    assert(again.paths[0].speedLimit == road.speedLimit);
}

@("splines.rejectsBadInput") unittest {
    import std.exception : assertThrown;
    assertThrown(parseSplineSetKdl(`splines format="x" version=1`));
    assertThrown(parseSplineSetKdl(`splines format="game-engine.splines" version=1 { spline "a" { point (0,0,0); } }`));
    assertThrown(parseSplineSetKdl(`splines format="game-engine.splines" version=1 { spline "a" widht=3 { point (0,0,0); point (1,0,0); } }`));
    assertThrown(parseSplineSetKdl(`splines format="game-engine.splines" version=1 { spline "a" kind="nurbs" { point (0,0,0); point (1,0,0); } }`));
}
