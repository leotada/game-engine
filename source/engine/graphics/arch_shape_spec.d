/// Pure-CPU specification, `proc://` URI codec, and analytic bounds for
/// parametric architectural primitives (`beveledBox`, `ramp`, `stairs`, `pillar`,
/// `arch`, `hollowRoom`).
///
/// Separated from `engine.graphics.arch_shapes` so `df` CLI tools and
/// `validateScene` can parse, format, and validate `proc://` URIs without
/// pulling in GPU/TexMesh dependencies.
module engine.graphics.arch_shape_spec;

import std.algorithm : startsWith;
import std.conv : to;
import std.format : format; // lint:allow(no-format-in-hotpath): load-time/CLI proc:// URI serialization
import std.math : abs, isFinite;
import std.string : split, strip;

import engine.core.pod : isPod;
import engine.math.bounds : Aabb;
import engine.math.vec : Vec3;

@safe:

/// Supported procedural architectural shape kinds.
enum ArchShapeKind : ubyte {
    beveledBox = 0,
    ramp       = 1,
    stairs     = 2,
    pillar     = 3,
    arch       = 4,
    hollowRoom = 5,
}

/// Pure-POD parameter specification for a procedural architectural shape.
struct ArchShapeSpec {
    ArchShapeKind kind = ArchShapeKind.beveledBox;
    /// Primary dimensions:
    /// - beveledBox: `(sx, sy, sz)`
    /// - ramp / stairs: `(width, height, length/depth)`
    /// - pillar: `(radius, height, capHeight)`
    /// - arch: `(span, height, depth)`
    /// - hollowRoom: inner `(width, height, depth)`
    Vec3 size = Vec3(1.0f, 1.0f, 1.0f);
    /// Secondary scalar (`bevel`, `thickness`, `wallThickness`).
    float paramA = 0.03f;
    /// Tertiary scalar (`doorWidth` for `hollowRoom`).
    float paramB = 1.4f;
    /// Quaternary scalar (`doorHeight` for `hollowRoom`).
    float paramC = 2.4f;
    /// Discrete count (`steps` for `stairs`, `segments` for `pillar`/`arch`).
    uint count = 16;
}
static assert(isPod!ArchShapeSpec);

/// True when `uri` uses the procedural `proc://` scheme.
bool isProcShapeUri(scope const(char)[] uri) pure nothrow @nogc {
    return uri.length > 7 && uri[0 .. 7] == "proc://";
}

/// Canonical KDL node / shape name for `kind`.
string archShapeKindName(ArchShapeKind kind) pure nothrow @nogc {
    final switch (kind) {
        case ArchShapeKind.beveledBox: return "beveledBox";
        case ArchShapeKind.ramp:       return "ramp";
        case ArchShapeKind.stairs:     return "stairs";
        case ArchShapeKind.pillar:     return "pillar";
        case ArchShapeKind.arch:       return "arch";
        case ArchShapeKind.hollowRoom: return "hollowRoom";
    }
}

/// Parse a shape name (`beveledBox`, `beveled_box`, `ramp`, `stairs`, `pillar`, `arch`, `hollowRoom`, `hollow_room`).
bool parseArchShapeKind(scope const(char)[] raw, out ArchShapeKind kind) pure nothrow @nogc {
    switch (raw) {
        case "beveledBox", "beveled_box": kind = ArchShapeKind.beveledBox; return true;
        case "ramp":                      kind = ArchShapeKind.ramp; return true;
        case "stairs":                    kind = ArchShapeKind.stairs; return true;
        case "pillar":                    kind = ArchShapeKind.pillar; return true;
        case "arch":                      kind = ArchShapeKind.arch; return true;
        case "hollowRoom", "hollow_room": kind = ArchShapeKind.hollowRoom; return true;
        default: return false;
    }
}

/// Construct a normalized `ArchShapeSpec` for `beveledBox`.
ArchShapeSpec makeBeveledBoxSpec(Vec3 size, float bevel = 0.03f) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.beveledBox;
    s.size = Vec3(clampPos(size.x, 1.0f), clampPos(size.y, 1.0f), clampPos(size.z, 1.0f));
    immutable float maxBevel = min3(s.size.x, s.size.y, s.size.z) * 0.45f;
    s.paramA = clampRange(bevel, 0.0f, maxBevel);
    return s;
}

/// Construct a normalized `ArchShapeSpec` for `ramp`.
ArchShapeSpec makeRampSpec(float width, float height, float length) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.ramp;
    s.size = Vec3(clampPos(width, 2.0f), clampPos(height, 1.0f), clampPos(length, 3.0f));
    return s;
}

/// Construct a normalized `ArchShapeSpec` for `stairs`.
ArchShapeSpec makeStairsSpec(float width, float height, float depth, uint steps) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.stairs;
    s.size = Vec3(clampPos(width, 2.0f), clampPos(height, 2.0f), clampPos(depth, 3.0f));
    s.count = steps < 1 ? 1 : (steps > 256 ? 256 : steps);
    return s;
}

/// Construct a normalized `ArchShapeSpec` for `pillar`.
ArchShapeSpec makePillarSpec(float radius, float height, uint segments = 16, float capHeight = 0.15f) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.pillar;
    immutable r = clampPos(radius, 0.35f);
    immutable h = clampPos(height, 3.0f);
    immutable maxCap = h * 0.45f;
    immutable cap = clampRange(capHeight, 0.0f, maxCap);
    s.size = Vec3(r, h, cap);
    s.count = segments < 3 ? 3 : (segments > 128 ? 128 : segments);
    return s;
}

/// Construct a normalized `ArchShapeSpec` for `arch`.
ArchShapeSpec makeArchSpec(float span, float height, float depth, float thickness, uint segments = 12) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.arch;
    immutable sp = clampPos(span, 2.4f);
    immutable th = clampRange(thickness, 0.02f, sp * 0.45f);
    immutable minH = sp * 0.5f + th + 0.05f;
    immutable h = height < minH ? minH : height;
    immutable d = clampPos(depth, 0.6f);
    s.size = Vec3(sp, h, d);
    s.paramA = th;
    s.count = segments < 3 ? 3 : (segments > 64 ? 64 : segments);
    return s;
}

/// Construct a normalized `ArchShapeSpec` for `hollowRoom`.
ArchShapeSpec makeHollowRoomSpec(Vec3 innerSize, float wallThickness, float doorWidth = 1.4f, float doorHeight = 2.4f) pure nothrow @nogc {
    ArchShapeSpec s;
    s.kind = ArchShapeKind.hollowRoom;
    s.size = Vec3(clampPos(innerSize.x, 8.0f), clampPos(innerSize.y, 4.0f), clampPos(innerSize.z, 8.0f));
    s.paramA = clampPos(wallThickness, 0.25f);
    s.paramB = clampRange(doorWidth, 0.0f, s.size.x * 0.95f);
    s.paramC = clampRange(doorHeight, 0.0f, s.size.y * 0.98f);
    return s;
}

/// Encode `spec` into a deterministic `proc://` asset URI.
string formatArchShapeUri(in ArchShapeSpec spec) pure {
    final switch (spec.kind) {
        case ArchShapeKind.beveledBox:
            return format("proc://beveled_box?sx=%s&sy=%s&sz=%s&bevel=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), fmtF(spec.size.z), fmtF(spec.paramA));
        case ArchShapeKind.ramp:
            return format("proc://ramp?w=%s&h=%s&l=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), fmtF(spec.size.z));
        case ArchShapeKind.stairs:
            return format("proc://stairs?w=%s&h=%s&d=%s&steps=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), fmtF(spec.size.z), spec.count);
        case ArchShapeKind.pillar:
            return format("proc://pillar?r=%s&h=%s&seg=%s&cap=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), spec.count, fmtF(spec.size.z));
        case ArchShapeKind.arch:
            return format("proc://arch?span=%s&h=%s&d=%s&t=%s&seg=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), fmtF(spec.size.z), fmtF(spec.paramA), spec.count);
        case ArchShapeKind.hollowRoom:
            return format("proc://hollow_room?ix=%s&iy=%s&iz=%s&wall=%s&dw=%s&dh=%s",
                fmtF(spec.size.x), fmtF(spec.size.y), fmtF(spec.size.z),
                fmtF(spec.paramA), fmtF(spec.paramB), fmtF(spec.paramC));
    }
}

/// Parse a `proc://` URI into `spec`. Returns `false` and a concise diagnostic on error.
bool parseArchShapeUri(scope const(char)[] uri, out ArchShapeSpec spec, out string errMsg) pure {
    if (!isProcShapeUri(uri)) {
        errMsg = "URI must start with 'proc://'";
        return false;
    }
    const(char)[] body_ = uri[7 .. $];
    ptrdiff_t qIdx = -1;
    foreach (i, c; body_) {
        if (c == '?') {
            qIdx = cast(ptrdiff_t) i;
            break;
        }
    }
    const(char)[] kindStr = qIdx >= 0 ? body_[0 .. qIdx] : body_;
    ArchShapeKind kind;
    if (!parseArchShapeKind(kindStr, kind)) {
        errMsg = "unknown proc:// shape '" ~ kindStr.idup ~ "'";
        return false;
    }

    // Defaults per kind.
    final switch (kind) {
        case ArchShapeKind.beveledBox: spec = makeBeveledBoxSpec(Vec3(1, 1, 1), 0.03f); break;
        case ArchShapeKind.ramp:       spec = makeRampSpec(2.0f, 1.0f, 3.0f); break;
        case ArchShapeKind.stairs:     spec = makeStairsSpec(2.0f, 2.0f, 3.0f, 8); break;
        case ArchShapeKind.pillar:     spec = makePillarSpec(0.35f, 3.0f, 16, 0.15f); break;
        case ArchShapeKind.arch:       spec = makeArchSpec(2.4f, 3.2f, 0.6f, 0.35f, 12); break;
        case ArchShapeKind.hollowRoom: spec = makeHollowRoomSpec(Vec3(8, 4, 8), 0.25f, 1.4f, 2.4f); break;
    }

    if (qIdx < 0 || qIdx + 1 >= body_.length)
        return true;

    immutable query = body_[qIdx + 1 .. $].idup;
    float sx = spec.size.x, sy = spec.size.y, sz = spec.size.z;
    float pA = spec.paramA, pB = spec.paramB, pC = spec.paramC;
    uint cnt = spec.count;

    foreach (pair; query.split('&')) {
        if (pair.length == 0) continue;
        ptrdiff_t eq = -1;
        foreach (i, c; pair) {
            if (c == '=') {
                eq = cast(ptrdiff_t) i;
                break;
            }
        }
        if (eq <= 0 || eq + 1 >= pair.length) {
            errMsg = "malformed proc:// query parameter '" ~ pair ~ "'";
            return false;
        }
        immutable k = pair[0 .. eq];
        immutable v = pair[eq + 1 .. $];

        if (k == "steps" || k == "seg" || k == "segments") {
            if (!tryParseUint(v, cnt)) {
                errMsg = "invalid integer for '" ~ k ~ "': " ~ v;
                return false;
            }
            continue;
        }

        float fv;
        if (!tryParseFloat(v, fv) || !isFinite(fv)) {
            errMsg = "invalid number for '" ~ k ~ "': " ~ v;
            return false;
        }
        switch (k) {
            case "sx", "w", "width", "r", "radius", "span", "ix": sx = fv; break;
            case "sy", "h", "height", "iy":                      sy = fv; break;
            case "sz", "l", "length", "d", "depth", "cap", "iz": sz = fv; break;
            case "bevel", "t", "thickness", "wall":              pA = fv; break;
            case "dw", "doorWidth":                              pB = fv; break;
            case "dh", "doorHeight":                             pC = fv; break;
            default:
                errMsg = "unknown proc:// parameter '" ~ k ~ "'";
                return false;
        }
    }

    final switch (kind) {
        case ArchShapeKind.beveledBox: spec = makeBeveledBoxSpec(Vec3(sx, sy, sz), pA); break;
        case ArchShapeKind.ramp:       spec = makeRampSpec(sx, sy, sz); break;
        case ArchShapeKind.stairs:     spec = makeStairsSpec(sx, sy, sz, cnt); break;
        case ArchShapeKind.pillar:     spec = makePillarSpec(sx, sy, cnt, sz); break;
        case ArchShapeKind.arch:       spec = makeArchSpec(sx, sy, sz, pA, cnt); break;
        case ArchShapeKind.hollowRoom: spec = makeHollowRoomSpec(Vec3(sx, sy, sz), pA, pB, pC); break;
    }
    return true;
}

/// Exact local-space AABB for `spec` (all shapes centered at local `(0, 0, 0)`).
Aabb archShapeSpecBounds(in ArchShapeSpec spec) pure nothrow @nogc {
    final switch (spec.kind) {
        case ArchShapeKind.beveledBox:
        case ArchShapeKind.ramp:
        case ArchShapeKind.stairs: {
            immutable h = Vec3(spec.size.x * 0.5f, spec.size.y * 0.5f, spec.size.z * 0.5f);
            return Aabb(-h, h);
        }
        case ArchShapeKind.pillar: {
            immutable r = spec.size.z > 0.0f ? spec.size.x * 1.25f : spec.size.x;
            immutable hh = spec.size.y * 0.5f;
            return Aabb(Vec3(-r, -hh, -r), Vec3(r, hh, r));
        }
        case ArchShapeKind.arch: {
            immutable hx = spec.size.x * 0.5f + spec.paramA;
            immutable hy = spec.size.y * 0.5f;
            immutable hz = spec.size.z * 0.5f;
            return Aabb(Vec3(-hx, -hy, -hz), Vec3(hx, hy, hz));
        }
        case ArchShapeKind.hollowRoom: {
            immutable w = spec.paramA;
            immutable hx = spec.size.x * 0.5f + w;
            immutable hy = spec.size.y * 0.5f + w;
            immutable hz = spec.size.z * 0.5f + w;
            return Aabb(Vec3(-hx, -hy, -hz), Vec3(hx, hy, hz));
        }
    }
}

/// Local AABB half-extents for `spec`.
Vec3 archShapeSpecHalfExtents(in ArchShapeSpec spec) pure nothrow @nogc {
    return archShapeSpecBounds(spec).halfExtents();
}

/// True when `localPos` lies strictly inside the open interior cavity of a `hollowRoom`
/// (used by `WorldOracle` so cameras inside a room do not trigger `CAMERA_CLIPPING`).
bool pointInHollowRoomInterior(in ArchShapeSpec spec, Vec3 localPos, float margin = 0.02f) pure nothrow @nogc {
    if (spec.kind != ArchShapeKind.hollowRoom) return false;
    immutable hx = spec.size.x * 0.5f - margin;
    immutable hy = spec.size.y * 0.5f - margin;
    immutable hz = spec.size.z * 0.5f - margin;
    if (localPos.x >= -hx && localPos.x <= hx
        && localPos.y >= -hy && localPos.y <= hy
        && localPos.z >= -hz && localPos.z <= hz)
        return true;

    // Also allow the open +Z doorway passage.
    if (spec.paramB > margin * 2.0f && spec.paramC > margin * 2.0f) {
        immutable hdw = spec.paramB * 0.5f - margin;
        immutable doorTop = -spec.size.y * 0.5f + spec.paramC - margin;
        immutable outerZ = spec.size.z * 0.5f + spec.paramA + margin;
        if (localPos.x >= -hdw && localPos.x <= hdw
            && localPos.y >= -hy && localPos.y <= doorTop
            && localPos.z >= hz && localPos.z <= outerZ)
            return true;
    }
    return false;
}

private float clampPos(float v, float fallback) pure nothrow @nogc {
    if (!isFinite(v) || v <= 1e-4f) return fallback;
    return v;
}

private float clampRange(float v, float lo, float hi) pure nothrow @nogc {
    if (!isFinite(v)) return lo;
    if (hi < lo) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

private float min3(float a, float b, float c) pure nothrow @nogc {
    immutable ab = a < b ? a : b;
    return ab < c ? ab : c;
}

private string fmtF(float v) pure {
    immutable rounded = cast(int)(v * 1000.0f + (v >= 0 ? 0.5f : -0.5f));
    if (abs(v - rounded / 1000.0f) < 1e-4f) {
        // Trim trailing zeros cleanly for compact URIs.
        string s = format("%.3f", v);
        while (s.length > 1 && s[$ - 1] == '0')
            s = s[0 .. $ - 1];
        if (s.length > 1 && s[$ - 1] == '.')
            s = s[0 .. $ - 1];
        return s;
    }
    return format("%.4g", v);
}

private bool tryParseFloat(scope const(char)[] s, out float val) pure nothrow {
    try {
        val = to!float(s);
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool tryParseUint(scope const(char)[] s, out uint val) pure nothrow {
    try {
        val = to!uint(s);
        return true;
    } catch (Exception) {
        return false;
    }
}

@("archShapeSpec.uriRoundTripAndBounds")
unittest {
    ArchShapeSpec[] specs = [
        makeBeveledBoxSpec(Vec3(2, 1, 3), 0.05f),
        makeRampSpec(2.5f, 1.2f, 4.0f),
        makeStairsSpec(2.0f, 2.4f, 3.6f, 10),
        makePillarSpec(0.4f, 3.5f, 16, 0.2f),
        makeArchSpec(3.0f, 3.6f, 0.8f, 0.4f, 12),
        makeHollowRoomSpec(Vec3(10, 4, 8), 0.3f, 1.5f, 2.5f),
    ];

    foreach (s; specs) {
        immutable uri = formatArchShapeUri(s);
        assert(isProcShapeUri(uri));
        ArchShapeSpec parsed;
        string errMsg;
        assert(parseArchShapeUri(uri, parsed, errMsg), errMsg);
        assert(parsed.kind == s.kind);
        assert(parsed.count == s.count);
        assert(abs(parsed.size.x - s.size.x) < 1e-3f);
        assert(abs(parsed.size.y - s.size.y) < 1e-3f);
        assert(abs(parsed.size.z - s.size.z) < 1e-3f);
        assert(abs(parsed.paramA - s.paramA) < 1e-3f);
        assert(!archShapeSpecBounds(parsed).empty());
    }

    ArchShapeSpec bad;
    string err;
    assert(!parseArchShapeUri("proc://unknown?x=1", bad, err));
    assert(!parseArchShapeUri("assets/foo.glb", bad, err));
    assert(pointInHollowRoomInterior(specs[5], Vec3(0, 0, 0)));
    assert(!pointInHollowRoomInterior(specs[5], Vec3(5.1f, 0, 0)));
}
