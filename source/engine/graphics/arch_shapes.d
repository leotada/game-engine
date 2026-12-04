/// Parametric architectural and level-blockout `MeshData` builders.
///
/// Produces watertight, outward-wound, unit-normal `MeshData` centered at
/// local `(0, 0, 0)` along with exact `Aabb` bounds and Box3D convex hull points.
/// All shapes are also addressable via `proc://` URIs (`engine.graphics.arch_shape_spec`).
module engine.graphics.arch_shapes;

import std.math : cos, sin, sqrt, PI;

public import engine.graphics.arch_shape_spec;
import engine.graphics.shapes : MeshData, box;
import engine.graphics.types : TexVert;
import engine.math.bounds : Aabb;
import engine.math.vec : Vec3;

@safe:

/// Bundled procedural mesh with exact local bounds and convex hull sample points.
struct ArchShape {
    MeshData mesh;
    Aabb bounds;
    Vec3[] hullPoints;
}

/// Compute exact axis-aligned bounding box from `mesh.vertices`.
Aabb computeMeshBounds(in MeshData mesh) pure nothrow @nogc {
    return Aabb.fromPositions(mesh.vertices);
}

// ---------------------------------------------------------------------------
// Public MeshData builders
// ---------------------------------------------------------------------------

/// Axis-aligned box of dimensions `size` with chamfered edges of width `bevel`.
MeshData beveledBox(Vec3 size, float bevel = 0.03f) pure {
    immutable spec = makeBeveledBoxSpec(size, bevel);
    immutable hx = spec.size.x * 0.5f;
    immutable hy = spec.size.y * 0.5f;
    immutable hz = spec.size.z * 0.5f;
    immutable b = spec.paramA;

    if (b <= 1e-5f)
        return box(spec.size.x, spec.size.y, spec.size.z);

    immutable ix = hx - b;
    immutable iy = hy - b;
    immutable iz = hz - b;

    MeshData d;

    // 6 main faces (each uses the inner rectangle inset by `b`).
    // +Z / -Z
    emitQuad(d, Vec3(-ix, -iy,  hz), Vec3( ix, -iy,  hz), Vec3( ix,  iy,  hz), Vec3(-ix,  iy,  hz), Vec3(0, 0, 1));
    emitQuad(d, Vec3( ix, -iy, -hz), Vec3(-ix, -iy, -hz), Vec3(-ix,  iy, -hz), Vec3( ix,  iy, -hz), Vec3(0, 0, -1));
    // +X / -X
    emitQuad(d, Vec3( hx, -iy,  iz), Vec3( hx, -iy, -iz), Vec3( hx,  iy, -iz), Vec3( hx,  iy,  iz), Vec3(1, 0, 0));
    emitQuad(d, Vec3(-hx, -iy, -iz), Vec3(-hx, -iy,  iz), Vec3(-hx,  iy,  iz), Vec3(-hx,  iy, -iz), Vec3(-1, 0, 0));
    // +Y / -Y
    emitQuad(d, Vec3(-ix,  hy,  iz), Vec3( ix,  hy,  iz), Vec3( ix,  hy, -iz), Vec3(-ix,  hy, -iz), Vec3(0, 1, 0));
    emitQuad(d, Vec3(-ix, -hy, -iz), Vec3( ix, -hy, -iz), Vec3( ix, -hy,  iz), Vec3(-ix, -hy,  iz), Vec3(0, -1, 0));

    enum float invSqrt2 = 0.70710678f;
    // 4 vertical edges (±X, ±Z)
    emitQuad(d, Vec3( ix, -iy,  hz), Vec3( hx, -iy,  iz), Vec3( hx,  iy,  iz), Vec3( ix,  iy,  hz), Vec3( invSqrt2, 0,  invSqrt2));
    emitQuad(d, Vec3( hx, -iy, -iz), Vec3( ix, -iy, -hz), Vec3( ix,  iy, -hz), Vec3( hx,  iy, -iz), Vec3( invSqrt2, 0, -invSqrt2));
    emitQuad(d, Vec3(-ix, -iy, -hz), Vec3(-hx, -iy, -iz), Vec3(-hx,  iy, -iz), Vec3(-ix,  iy, -hz), Vec3(-invSqrt2, 0, -invSqrt2));
    emitQuad(d, Vec3(-hx, -iy,  iz), Vec3(-ix, -iy,  hz), Vec3(-ix,  iy,  hz), Vec3(-hx,  iy,  iz), Vec3(-invSqrt2, 0,  invSqrt2));

    // 4 top horizontal edges (+Y, ±X / ±Z)
    emitQuad(d, Vec3(-ix,  iy,  hz), Vec3( ix,  iy,  hz), Vec3( ix,  hy,  iz), Vec3(-ix,  hy,  iz), Vec3(0,  invSqrt2,  invSqrt2));
    emitQuad(d, Vec3( ix,  iy, -hz), Vec3(-ix,  iy, -hz), Vec3(-ix,  hy, -iz), Vec3( ix,  hy, -iz), Vec3(0,  invSqrt2, -invSqrt2));
    emitQuad(d, Vec3( hx,  iy,  iz), Vec3( hx,  iy, -iz), Vec3( ix,  hy, -iz), Vec3( ix,  hy,  iz), Vec3( invSqrt2,  invSqrt2, 0));
    emitQuad(d, Vec3(-hx,  iy, -iz), Vec3(-hx,  iy,  iz), Vec3(-ix,  hy,  iz), Vec3(-ix,  hy, -iz), Vec3(-invSqrt2,  invSqrt2, 0));

    // 4 bottom horizontal edges (-Y, ±X / ±Z)
    emitQuad(d, Vec3( ix, -iy,  hz), Vec3(-ix, -iy,  hz), Vec3(-ix, -hy,  iz), Vec3( ix, -hy,  iz), Vec3(0, -invSqrt2,  invSqrt2));
    emitQuad(d, Vec3(-ix, -iy, -hz), Vec3( ix, -iy, -hz), Vec3( ix, -hy, -iz), Vec3(-ix, -hy, -iz), Vec3(0, -invSqrt2, -invSqrt2));
    emitQuad(d, Vec3( hx, -iy, -iz), Vec3( hx, -iy,  iz), Vec3( ix, -hy,  iz), Vec3( ix, -hy, -iz), Vec3( invSqrt2, -invSqrt2, 0));
    emitQuad(d, Vec3(-hx, -iy,  iz), Vec3(-hx, -iy, -iz), Vec3(-ix, -hy, -iz), Vec3(-ix, -hy,  iz), Vec3(-invSqrt2, -invSqrt2, 0));

    // 8 corner bevel triangles
    enum float invSqrt3 = 0.57735027f;
    emitTri(d, Vec3( ix,  iy,  hz), Vec3( hx,  iy,  iz), Vec3( ix,  hy,  iz), Vec3( invSqrt3,  invSqrt3,  invSqrt3));
    emitTri(d, Vec3( hx,  iy, -iz), Vec3( ix,  iy, -hz), Vec3( ix,  hy, -iz), Vec3( invSqrt3,  invSqrt3, -invSqrt3));
    emitTri(d, Vec3(-ix,  iy, -hz), Vec3(-hx,  iy, -iz), Vec3(-ix,  hy, -iz), Vec3(-invSqrt3,  invSqrt3, -invSqrt3));
    emitTri(d, Vec3(-hx,  iy,  iz), Vec3(-ix,  iy,  hz), Vec3(-ix,  hy,  iz), Vec3(-invSqrt3,  invSqrt3,  invSqrt3));

    emitTri(d, Vec3( hx, -iy,  iz), Vec3( ix, -iy,  hz), Vec3( ix, -hy,  iz), Vec3( invSqrt3, -invSqrt3,  invSqrt3));
    emitTri(d, Vec3( ix, -iy, -hz), Vec3( hx, -iy, -iz), Vec3( ix, -hy, -iz), Vec3( invSqrt3, -invSqrt3, -invSqrt3));
    emitTri(d, Vec3(-hx, -iy, -iz), Vec3(-ix, -iy, -hz), Vec3(-ix, -hy, -iz), Vec3(-invSqrt3, -invSqrt3, -invSqrt3));
    emitTri(d, Vec3(-ix, -iy,  hz), Vec3(-hx, -iy,  iz), Vec3(-ix, -hy,  iz), Vec3(-invSqrt3, -invSqrt3,  invSqrt3));

    return d;
}

/// Wedge ramp centered at origin, climbing from `+Z` (low) to `-Z` (high).
MeshData ramp(float width, float height, float length) pure {
    immutable spec = makeRampSpec(width, height, length);
    immutable hx = spec.size.x * 0.5f;
    immutable hy = spec.size.y * 0.5f;
    immutable hz = spec.size.z * 0.5f;

    MeshData d;
    immutable slopeN = Vec3(0.0f, spec.size.z, spec.size.y).normalized();

    // Bottom (-Y)
    emitQuad(d, Vec3(-hx, -hy, -hz), Vec3( hx, -hy, -hz), Vec3( hx, -hy,  hz), Vec3(-hx, -hy,  hz), Vec3(0, -1, 0));
    // Back (-Z)
    emitQuad(d, Vec3( hx, -hy, -hz), Vec3(-hx, -hy, -hz), Vec3(-hx,  hy, -hz), Vec3( hx,  hy, -hz), Vec3(0, 0, -1));
    // Slope (+Y/+Z)
    emitQuad(d, Vec3(-hx, -hy,  hz), Vec3( hx, -hy,  hz), Vec3( hx,  hy, -hz), Vec3(-hx,  hy, -hz), slopeN);
    // Left (-X) and Right (+X) triangles
    emitTri(d, Vec3(-hx, -hy, -hz), Vec3(-hx, -hy,  hz), Vec3(-hx,  hy, -hz), Vec3(-1, 0, 0));
    emitTri(d, Vec3( hx, -hy,  hz), Vec3( hx, -hy, -hz), Vec3( hx,  hy, -hz), Vec3( 1, 0, 0));

    return d;
}

/// Watertight flight of `steps` stairs centered at origin, climbing from `+Z` to `-Z`.
MeshData stairs(float width, float height, float depth, uint steps) pure {
    immutable spec = makeStairsSpec(width, height, depth, steps);
    immutable hx = spec.size.x * 0.5f;
    immutable hy = spec.size.y * 0.5f;
    immutable hz = spec.size.z * 0.5f;
    immutable n = spec.count;
    immutable stepH = spec.size.y / cast(float) n;
    immutable stepD = spec.size.z / cast(float) n;

    MeshData d;
    // Bottom (-Y) & Back (-Z)
    emitQuad(d, Vec3(-hx, -hy, -hz), Vec3( hx, -hy, -hz), Vec3( hx, -hy,  hz), Vec3(-hx, -hy,  hz), Vec3(0, -1, 0));
    emitQuad(d, Vec3( hx, -hy, -hz), Vec3(-hx, -hy, -hz), Vec3(-hx,  hy, -hz), Vec3( hx,  hy, -hz), Vec3(0, 0, -1));

    foreach (i; 0 .. n) {
        immutable float yBot = -hy + cast(float) i * stepH;
        immutable float yTop = -hy + cast(float)(i + 1) * stepH;
        immutable float zFront = hz - cast(float) i * stepD;
        immutable float zBack = hz - cast(float)(i + 1) * stepD;

        // Riser (+Z)
        emitQuad(d, Vec3(-hx, yBot, zFront), Vec3(hx, yBot, zFront), Vec3(hx, yTop, zFront), Vec3(-hx, yTop, zFront), Vec3(0, 0, 1));
        // Tread (+Y)
        emitQuad(d, Vec3(-hx, yTop, zFront), Vec3(hx, yTop, zFront), Vec3(hx, yTop, zBack), Vec3(-hx, yTop, zBack), Vec3(0, 1, 0));
        // Left (-X) & Right (+X) column faces
        emitQuad(d, Vec3(-hx, -hy, zBack), Vec3(-hx, -hy, zFront), Vec3(-hx, yTop, zFront), Vec3(-hx, yTop, zBack), Vec3(-1, 0, 0));
        emitQuad(d, Vec3( hx, -hy, zFront), Vec3( hx, -hy, zBack), Vec3( hx, yTop, zBack), Vec3( hx, yTop, zFront), Vec3( 1, 0, 0));
    }

    return d;
}

/// Architectural pillar with cylindrical shaft and optional square plinth & capital.
MeshData pillar(float radius, float height, uint segments = 16, float capHeight = 0.15f) pure {
    immutable spec = makePillarSpec(radius, height, segments, capHeight);
    immutable r = spec.size.x;
    immutable h = spec.size.y;
    immutable cap = spec.size.z;
    immutable segs = spec.count;
    immutable hy = h * 0.5f;
    immutable shaftBot = -hy + cap;
    immutable shaftTop = hy - cap;

    MeshData d;
    if (cap > 1e-5f) {
        immutable capHalf = r * 1.25f;
        emitBoxSlab(d, Vec3(-capHalf, -hy, -capHalf), Vec3(capHalf, shaftBot, capHalf));
        emitBoxSlab(d, Vec3(-capHalf, shaftTop, -capHalf), Vec3(capHalf, hy, capHalf));
    }

    // Cylindrical shaft
    immutable uint sideBase = cast(uint) d.vertices.length;
    foreach (s; 0 .. segs + 1) {
        immutable float u = cast(float) s / cast(float) segs;
        immutable float theta = u * 2.0f * PI;
        immutable float cx = cast(float) cos(theta);
        immutable float cz = -cast(float) sin(theta);
        d.vertices ~= TexVert([cx * r, shaftTop, cz * r], [cx, 0.0f, cz], [u, 1.0f]);
        d.vertices ~= TexVert([cx * r, shaftBot, cz * r], [cx, 0.0f, cz], [u, 0.0f]);
    }
    foreach (s; 0 .. segs) {
        immutable uint i0 = sideBase + s * 2;
        immutable uint i1 = i0 + 1;
        immutable uint i2 = i0 + 2;
        immutable uint i3 = i0 + 3;
        d.indices ~= [i0, i1, i2, i2, i1, i3];
    }

    if (cap <= 1e-5f) {
        // Top & bottom circular caps when no square plinth/capital is present.
        immutable uint topCenter = cast(uint) d.vertices.length;
        d.vertices ~= TexVert([0, shaftTop, 0], [0, 1, 0], [0.5f, 0.5f]);
        foreach (s; 0 .. segs) {
            immutable float theta = (cast(float) s / cast(float) segs) * 2.0f * PI;
            immutable float cx = cast(float) cos(theta);
            immutable float cz = -cast(float) sin(theta);
            d.vertices ~= TexVert([cx * r, shaftTop, cz * r], [0, 1, 0], [0.5f + cx * 0.5f, 0.5f - cz * 0.5f]);
        }
        foreach (s; 0 .. segs) {
            immutable uint next = (s + 1) % segs;
            d.indices ~= [topCenter, topCenter + 1 + s, topCenter + 1 + next];
        }

        immutable uint botCenter = cast(uint) d.vertices.length;
        d.vertices ~= TexVert([0, shaftBot, 0], [0, -1, 0], [0.5f, 0.5f]);
        foreach (s; 0 .. segs) {
            immutable float theta = (cast(float) s / cast(float) segs) * 2.0f * PI;
            immutable float cx = cast(float) cos(theta);
            immutable float cz = -cast(float) sin(theta);
            d.vertices ~= TexVert([cx * r, shaftBot, cz * r], [0, -1, 0], [0.5f + cx * 0.5f, 0.5f + cz * 0.5f]);
        }
        foreach (s; 0 .. segs) {
            immutable uint next = (s + 1) % segs;
            d.indices ~= [botCenter, botCenter + 1 + next, botCenter + 1 + s];
        }
    }

    return d;
}

/// Semicircular archway with two vertical piers centered at local `(0, 0, 0)`.
MeshData arch(float span, float height, float depth, float thickness, uint segments = 12) pure {
    immutable spec = makeArchSpec(span, height, depth, thickness, segments);
    immutable rIn = spec.size.x * 0.5f;
    immutable rOut = rIn + spec.paramA;
    immutable hy = spec.size.y * 0.5f;
    immutable hz = spec.size.z * 0.5f;
    immutable segs = spec.count;
    immutable ySpring = hy - rOut;

    MeshData d;
    if (ySpring > -hy + 1e-4f) {
        emitBoxSlab(d, Vec3(-rOut, -hy, -hz), Vec3(-rIn, ySpring, hz));
        emitBoxSlab(d, Vec3( rIn, -hy, -hz), Vec3( rOut, ySpring, hz));
    }

    foreach (s; 0 .. segs) {
        immutable float a0 = (cast(float) s / cast(float) segs) * PI;
        immutable float a1 = (cast(float)(s + 1) / cast(float) segs) * PI;
        immutable float c0 = cast(float) cos(a0), s0 = cast(float) sin(a0);
        immutable float c1 = cast(float) cos(a1), s1 = cast(float) sin(a1);

        immutable Vec3 in0F  = Vec3(c0 * rIn,  ySpring + s0 * rIn,   hz);
        immutable Vec3 out0F = Vec3(c0 * rOut, ySpring + s0 * rOut,  hz);
        immutable Vec3 out1F = Vec3(c1 * rOut, ySpring + s1 * rOut,  hz);
        immutable Vec3 in1F  = Vec3(c1 * rIn,  ySpring + s1 * rIn,   hz);

        immutable Vec3 in0B  = Vec3(c0 * rIn,  ySpring + s0 * rIn,  -hz);
        immutable Vec3 out0B = Vec3(c0 * rOut, ySpring + s0 * rOut, -hz);
        immutable Vec3 out1B = Vec3(c1 * rOut, ySpring + s1 * rOut, -hz);
        immutable Vec3 in1B  = Vec3(c1 * rIn,  ySpring + s1 * rIn,  -hz);

        // Front (+Z) & Back (-Z)
        emitQuad(d, in0F, out0F, out1F, in1F, Vec3(0, 0, 1));
        emitQuad(d, out0B, in0B, in1B, out1B, Vec3(0, 0, -1));

        // Outer extrados & inner intrados
        immutable float aMid = (a0 + a1) * 0.5f;
        immutable Vec3 outN = Vec3(cast(float) cos(aMid), cast(float) sin(aMid), 0.0f).normalized();
        emitQuad(d, out0F, out0B, out1B, out1F, outN);
        emitQuad(d, in0B, in0F, in1F, in1B, -outN);
    }

    return d;
}

/// Watertight hollow room with floor, ceiling, 3 solid walls, and a `+Z` doorway.
MeshData hollowRoom(Vec3 innerSize, float wallThickness, float doorWidth = 1.4f, float doorHeight = 2.4f) pure {
    immutable spec = makeHollowRoomSpec(innerSize, wallThickness, doorWidth, doorHeight);
    immutable ix = spec.size.x * 0.5f;
    immutable iy = spec.size.y * 0.5f;
    immutable iz = spec.size.z * 0.5f;
    immutable w = spec.paramA;
    immutable dw = spec.paramB;
    immutable dh = spec.paramC;

    immutable ox = ix + w;
    immutable oy = iy + w;
    immutable oz = iz + w;

    MeshData d;
    // Floor (-Y) & Ceiling (+Y)
    emitBoxSlab(d, Vec3(-ox, -oy, -oz), Vec3(ox, -iy, oz));
    emitBoxSlab(d, Vec3(-ox,  iy, -oz), Vec3(ox,  oy, oz));
    // Left (-X) & Right (+X)
    emitBoxSlab(d, Vec3(-ox, -iy, -oz), Vec3(-ix, iy, oz));
    emitBoxSlab(d, Vec3( ix, -iy, -oz), Vec3( ox, iy, oz));
    // Back (-Z)
    emitBoxSlab(d, Vec3(-ix, -iy, -oz), Vec3(ix, iy, -iz));

    // Front (+Z) with centered doorway
    if (dw <= 1e-4f || dh <= 1e-4f) {
        emitBoxSlab(d, Vec3(-ix, -iy, iz), Vec3(ix, iy, oz));
    } else {
        immutable hdw = dw * 0.5f;
        if (ix - hdw > 1e-4f) {
            emitBoxSlab(d, Vec3(-ix, -iy, iz), Vec3(-hdw, iy, oz));
            emitBoxSlab(d, Vec3(hdw, -iy, iz), Vec3(  ix, iy, oz));
        }
        immutable lintelBot = -iy + dh;
        if (iy - lintelBot > 1e-4f) {
            emitBoxSlab(d, Vec3(-hdw, lintelBot, iz), Vec3(hdw, iy, oz));
        }
    }

    return d;
}

// ---------------------------------------------------------------------------
// ArchShape (Mesh + Aabb + Convex Hull)
// ---------------------------------------------------------------------------

ArchShape beveledBoxShape(Vec3 size, float bevel = 0.03f) pure {
    return buildArchShape(makeBeveledBoxSpec(size, bevel));
}

ArchShape rampShape(float width, float height, float length) pure {
    return buildArchShape(makeRampSpec(width, height, length));
}

ArchShape stairsShape(float width, float height, float depth, uint steps) pure {
    return buildArchShape(makeStairsSpec(width, height, depth, steps));
}

ArchShape pillarShape(float radius, float height, uint segments = 16, float capHeight = 0.15f) pure {
    return buildArchShape(makePillarSpec(radius, height, segments, capHeight));
}

ArchShape archShape(float span, float height, float depth, float thickness, uint segments = 12) pure {
    return buildArchShape(makeArchSpec(span, height, depth, thickness, segments));
}

ArchShape hollowRoomShape(Vec3 innerSize, float wallThickness, float doorWidth = 1.4f, float doorHeight = 2.4f) pure {
    return buildArchShape(makeHollowRoomSpec(innerSize, wallThickness, doorWidth, doorHeight));
}

/// Build `ArchShape` (mesh, exact bounds, and Box3D hull points) from `spec`.
ArchShape buildArchShape(in ArchShapeSpec spec) pure {
    ArchShape outShape;
    final switch (spec.kind) {
        case ArchShapeKind.beveledBox:
            outShape.mesh = beveledBox(spec.size, spec.paramA);
            break;
        case ArchShapeKind.ramp:
            outShape.mesh = ramp(spec.size.x, spec.size.y, spec.size.z);
            break;
        case ArchShapeKind.stairs:
            outShape.mesh = stairs(spec.size.x, spec.size.y, spec.size.z, spec.count);
            break;
        case ArchShapeKind.pillar:
            outShape.mesh = pillar(spec.size.x, spec.size.y, spec.count, spec.size.z);
            break;
        case ArchShapeKind.arch:
            outShape.mesh = arch(spec.size.x, spec.size.y, spec.size.z, spec.paramA, spec.count);
            break;
        case ArchShapeKind.hollowRoom:
            outShape.mesh = hollowRoom(spec.size, spec.paramA, spec.paramB, spec.paramC);
            break;
    }
    outShape.bounds = computeMeshBounds(outShape.mesh);
    outShape.hullPoints = sampleHullPoints(outShape.mesh, 64);
    return outShape;
}

// ---------------------------------------------------------------------------
// Internal geometry helpers
// ---------------------------------------------------------------------------

private void emitBoxSlab(ref MeshData d, Vec3 mn, Vec3 mx) pure {
    emitQuad(d, Vec3(mn.x, mn.y, mx.z), Vec3(mx.x, mn.y, mx.z), Vec3(mx.x, mx.y, mx.z), Vec3(mn.x, mx.y, mx.z), Vec3(0, 0, 1));
    emitQuad(d, Vec3(mx.x, mn.y, mn.z), Vec3(mn.x, mn.y, mn.z), Vec3(mn.x, mx.y, mn.z), Vec3(mx.x, mx.y, mn.z), Vec3(0, 0, -1));
    emitQuad(d, Vec3(mx.x, mn.y, mx.z), Vec3(mx.x, mn.y, mn.z), Vec3(mx.x, mx.y, mn.z), Vec3(mx.x, mx.y, mx.z), Vec3(1, 0, 0));
    emitQuad(d, Vec3(mn.x, mn.y, mn.z), Vec3(mn.x, mn.y, mx.z), Vec3(mn.x, mx.y, mx.z), Vec3(mn.x, mx.y, mn.z), Vec3(-1, 0, 0));
    emitQuad(d, Vec3(mn.x, mx.y, mx.z), Vec3(mx.x, mx.y, mx.z), Vec3(mx.x, mx.y, mn.z), Vec3(mn.x, mx.y, mn.z), Vec3(0, 1, 0));
    emitQuad(d, Vec3(mn.x, mn.y, mn.z), Vec3(mx.x, mn.y, mn.z), Vec3(mx.x, mn.y, mx.z), Vec3(mn.x, mn.y, mx.z), Vec3(0, -1, 0));
}

private void emitQuad(ref MeshData d, Vec3 p0, Vec3 p1, Vec3 p2, Vec3 p3, Vec3 n) pure {
    immutable unitN = n.normalized();
    immutable base = cast(uint) d.vertices.length;

    immutable float[2] uv0 = boxUv(p0, unitN);
    immutable float[2] uv1 = boxUv(p1, unitN);
    immutable float[2] uv2 = boxUv(p2, unitN);
    immutable float[2] uv3 = boxUv(p3, unitN);

    d.vertices ~= TexVert([p0.x, p0.y, p0.z], [unitN.x, unitN.y, unitN.z], uv0);
    d.vertices ~= TexVert([p1.x, p1.y, p1.z], [unitN.x, unitN.y, unitN.z], uv1);
    d.vertices ~= TexVert([p2.x, p2.y, p2.z], [unitN.x, unitN.y, unitN.z], uv2);
    d.vertices ~= TexVert([p3.x, p3.y, p3.z], [unitN.x, unitN.y, unitN.z], uv3);

    immutable crossN = (p1 - p0).cross(p2 - p0);
    if (crossN.dot(unitN) >= 0.0f) {
        d.indices ~= [base, base + 1, base + 2, base, base + 2, base + 3];
    } else {
        d.indices ~= [base, base + 2, base + 1, base, base + 3, base + 2];
    }
}

private void emitTri(ref MeshData d, Vec3 p0, Vec3 p1, Vec3 p2, Vec3 n) pure {
    immutable unitN = n.normalized();
    immutable base = cast(uint) d.vertices.length;

    d.vertices ~= TexVert([p0.x, p0.y, p0.z], [unitN.x, unitN.y, unitN.z], boxUv(p0, unitN));
    d.vertices ~= TexVert([p1.x, p1.y, p1.z], [unitN.x, unitN.y, unitN.z], boxUv(p1, unitN));
    d.vertices ~= TexVert([p2.x, p2.y, p2.z], [unitN.x, unitN.y, unitN.z], boxUv(p2, unitN));

    immutable crossN = (p1 - p0).cross(p2 - p0);
    if (crossN.dot(unitN) >= 0.0f) {
        d.indices ~= [base, base + 1, base + 2];
    } else {
        d.indices ~= [base, base + 2, base + 1];
    }
}

private float[2] boxUv(Vec3 p, Vec3 n) pure nothrow @nogc {
    immutable ax = n.x < 0 ? -n.x : n.x;
    immutable ay = n.y < 0 ? -n.y : n.y;
    immutable az = n.z < 0 ? -n.z : n.z;
    if (ax >= ay && ax >= az)
        return [p.z, p.y];
    if (ay >= ax && ay >= az)
        return [p.x, p.z];
    return [p.x, p.y];
}

private Vec3[] sampleHullPoints(in MeshData mesh, size_t maxCount) pure {
    if (mesh.vertices.length == 0)
        return null;
    if (mesh.vertices.length <= maxCount) {
        auto pts = new Vec3[mesh.vertices.length];
        foreach (i, ref v; mesh.vertices)
            pts[i] = Vec3(v.pos[0], v.pos[1], v.pos[2]);
        return pts;
    }
    auto pts = new Vec3[maxCount];
    immutable size_t step = mesh.vertices.length / maxCount;
    foreach (i; 0 .. maxCount) {
        const ref v = mesh.vertices[i * step];
        pts[i] = Vec3(v.pos[0], v.pos[1], v.pos[2]);
    }
    return pts;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("archShapes.windingNormalsUvsAndBounds")
unittest {
    import std.math : abs, isFinite;

    ArchShapeSpec[] specs = [
        makeBeveledBoxSpec(Vec3(2.0f, 1.2f, 1.5f), 0.04f),
        makeBeveledBoxSpec(Vec3(1.0f, 1.0f, 1.0f), 0.0f),
        makeRampSpec(2.0f, 1.5f, 3.0f),
        makeStairsSpec(2.0f, 2.0f, 3.0f, 8),
        makePillarSpec(0.35f, 3.0f, 16, 0.15f),
        makePillarSpec(0.35f, 3.0f, 12, 0.0f),
        makeArchSpec(2.4f, 3.2f, 0.6f, 0.35f, 12),
        makeHollowRoomSpec(Vec3(8.0f, 4.0f, 8.0f), 0.25f, 1.4f, 2.4f),
        makeHollowRoomSpec(Vec3(6.0f, 3.0f, 6.0f), 0.25f, 0.0f, 0.0f),
    ];

    foreach (spec; specs) {
        auto shape = buildArchShape(spec);
        const mesh = shape.mesh;
        assert(mesh.vertices.length > 0);
        assert(mesh.indices.length > 0 && mesh.indices.length % 3 == 0);
        assert(shape.hullPoints.length > 0);

        foreach (ref v; mesh.vertices) {
            foreach (k; 0 .. 3) {
                assert(isFinite(v.pos[k]));
                assert(isFinite(v.normal[k]));
            }
            assert(isFinite(v.uv[0]) && isFinite(v.uv[1]));
            immutable nLen = Vec3(v.normal[0], v.normal[1], v.normal[2]).length();
            assert(abs(nLen - 1.0f) < 1e-3f);
        }

        for (size_t i = 0; i < mesh.indices.length; i += 3) {
            immutable i0 = mesh.indices[i];
            immutable i1 = mesh.indices[i + 1];
            immutable i2 = mesh.indices[i + 2];
            assert(i0 < mesh.vertices.length && i1 < mesh.vertices.length && i2 < mesh.vertices.length);

            immutable p0 = Vec3(mesh.vertices[i0].pos[0], mesh.vertices[i0].pos[1], mesh.vertices[i0].pos[2]);
            immutable p1 = Vec3(mesh.vertices[i1].pos[0], mesh.vertices[i1].pos[1], mesh.vertices[i1].pos[2]);
            immutable p2 = Vec3(mesh.vertices[i2].pos[0], mesh.vertices[i2].pos[1], mesh.vertices[i2].pos[2]);
            immutable crossN = (p1 - p0).cross(p2 - p0);
            if (crossN.lengthSquared() > 1e-10f) {
                immutable avgN = Vec3(
                    mesh.vertices[i0].normal[0] + mesh.vertices[i1].normal[0] + mesh.vertices[i2].normal[0],
                    mesh.vertices[i0].normal[1] + mesh.vertices[i1].normal[1] + mesh.vertices[i2].normal[1],
                    mesh.vertices[i0].normal[2] + mesh.vertices[i1].normal[2] + mesh.vertices[i2].normal[2],
                );
                assert(crossN.dot(avgN) > 0.0f);
            }
        }

        immutable expected = archShapeSpecBounds(spec);
        assert(abs(shape.bounds.min.x - expected.min.x) < 1e-2f);
        assert(abs(shape.bounds.min.y - expected.min.y) < 1e-2f);
        assert(abs(shape.bounds.min.z - expected.min.z) < 1e-2f);
        assert(abs(shape.bounds.max.x - expected.max.x) < 1e-2f);
        assert(abs(shape.bounds.max.y - expected.max.y) < 1e-2f);
        assert(abs(shape.bounds.max.z - expected.max.z) < 1e-2f);

        foreach (hp; shape.hullPoints) {
            assert(shape.bounds.contains(hp));
        }
    }
}
