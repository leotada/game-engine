// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// include/ozz/base/maths/internal/simd_math_sse-inl.h @ 744eb9d (scalar emulation)
/// Float helpers that reproduce, bit for bit, the operations upstream's offline tools perform
/// through the SSE4.1 backend (the oracle in `tools/ozz/golden/` is built for x86-64-v2).
///
/// Rules (plan §15.4): plain `float` arithmetic in upstream's evaluation order, `core.math.sqrt`
/// (an exact `sqrtss`), no `std.math` real-precision functions, no fused multiply-add.
/// `Dot4` is `dpps 0xff`, which sums `(x*x + y*y) + (z*z + w*w)`.
module engine.animation.offline.fmath;

import core.math : fsqrt = sqrt;
import engine.animation.math.scalar : Quat, Vec3;

@safe pure nothrow @nogc:

/// Upstream `Dot4` (`_mm_dp_ps(a, b, 0xff)`).
float dot4(float ax, float ay, float az, float aw, float bx, float by, float bz, float bw) {
    immutable float t1 = ax * bx + ay * by;
    immutable float t2 = az * bz + aw * bw;
    return t1 + t2;
}

float dot4(Quat a, Quat b) { return dot4(a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w); }

/// Upstream `Dot3` (`_mm_dp_ps(a, b, 0x7f)`): `(x*x + y*y) + z*z`.
float dot3(Vec3 a, Vec3 b) {
    immutable float t1 = a.x * b.x + a.y * b.y;
    immutable float t2 = a.z * b.z;
    return t1 + t2;
}

float sqrtf(float v) { return fsqrt(v); }

/// Upstream `NormalizeSafe4(v, safe)` on a quaternion held in a `SimdFloat4`.
Quat normalizeSafe4(Quat v, Quat safe) {
    immutable float sq = dot4(v, v);
    immutable float inv = 1.0f / fsqrt(sq);
    if (sq <= 0.0f) return safe;
    return Quat(v.x * inv, v.y * inv, v.z * inv, v.w * inv);
}

/// Upstream `Cross3`.
Vec3 cross3(Vec3 a, Vec3 b) {
    return Vec3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}

/// Upstream `Normalize3`: `dpps 0x7f` length, `1 / sqrt`, then a multiply per component.
Vec3 normalize3(Vec3 v) {
    immutable float inv = 1.0f / fsqrt(dot3(v, v));
    return Vec3(v.x * inv, v.y * inv, v.z * inv);
}

/// Upstream `ToQuaternion` of an orthonormal 3x3 matrix given by columns.
Quat toQuaternion(Vec3 c0, Vec3 c1, Vec3 c2) {
    immutable float xx = c0.x, yy = c1.y, zz = c2.z;
    // diag_sum lanes are (xx+yy)+zz, ...; only lanes 0 and 3 (both (xx+yy)+zz) are used.
    immutable float diagSum = (xx + yy) + zz;
    immutable float r0 = ((xx - yy) - zz) + 1.0f;
    immutable float r1 = ((yy - zz) - xx) + 1.0f;
    immutable float r2 = ((zz - xx) - yy) + 1.0f;
    immutable float r3 = diagSum + 1.0f;

    immutable float s0 = c1.z + c2.y, s1 = c2.x + c0.z, s2 = c0.y + c1.x;
    immutable float d0 = c1.z - c2.y, d1 = c2.x - c0.z, d2 = c0.y - c1.x;

    static float scaleOf(float r) {
        immutable float inv = 1.0f / fsqrt(r);
        return inv * 0.5f;
    }
    if (diagSum > 0.0f) {
        immutable sc = scaleOf(r3);
        return Quat(d0 * sc, d1 * sc, d2 * sc, r3 * sc);
    }
    if (zz > xx && zz > yy) {
        immutable sc = scaleOf(r2);
        return Quat(s1 * sc, s0 * sc, r2 * sc, d2 * sc);
    }
    if (yy > xx) {
        immutable sc = scaleOf(r1);
        return Quat(s2 * sc, r1 * sc, s0 * sc, d1 * sc);
    }
    immutable sc = scaleOf(r0);
    return Quat(r0 * sc, s2 * sc, s1 * sc, d0 * sc);
}

/// Upstream `ToAffine(Float4x4, Transform*)` (SSE path): decomposes a column-major affine
/// matrix into translation, rotation and scale. Fails when 2 of the 3 axes have zero scale.
bool toAffine(const float[16] m, out Vec3 translation, out Quat rotation, out Vec3 scale) {
    enum float kTolSq = 1e-16f;
    Vec3[3] c = [Vec3(m[0], m[1], m[2]), Vec3(m[4], m[5], m[6]), Vec3(m[8], m[9], m[10])];
    translation = Vec3(m[12], m[13], m[14]);

    // OZZ_MADD(row0, row0, OZZ_MADD(row1, row1, row2 * row2)), without FMA.
    float[3] dot, absScale;
    bool[3] zero;
    foreach (i; 0 .. 3) {
        dot[i] = c[i].x * c[i].x + (c[i].y * c[i].y + c[i].z * c[i].z);
        absScale[i] = fsqrt(dot[i]);
        zero[i] = dot[i] < kTolSq && dot[i] > -kTolSq;
    }

    Vec3[3] o;
    if (zero[0]) {
        if (zero[1] || zero[2]) return false;
        o[1] = Vec3(c[1].x / absScale[1], c[1].y / absScale[1], c[1].z / absScale[1]);
        o[0] = normalize3(cross3(o[1], c[2]));
        o[2] = normalize3(cross3(o[0], o[1]));
    } else if (zero[2]) {
        if (zero[0] || zero[1]) return false;
        o[0] = Vec3(c[0].x / absScale[0], c[0].y / absScale[0], c[0].z / absScale[0]);
        o[2] = normalize3(cross3(o[0], c[1]));
        o[1] = normalize3(cross3(o[2], o[0]));
    } else {
        if (zero[0] || zero[2]) return false;
        o[2] = Vec3(c[2].x / absScale[2], c[2].y / absScale[2], c[2].z / absScale[2]);
        o[1] = normalize3(cross3(o[2], c[0]));
        o[0] = normalize3(cross3(o[1], o[2]));
    }

    // Scale signs back from reflections.
    float[3] s;
    foreach (i; 0 .. 3) {
        immutable float sd = o[i].x * c[i].x + (o[i].y * c[i].y + o[i].z * c[i].z);
        s[i] = sd > 0.0f ? absScale[i] : 0.0f - absScale[i];
    }
    scale = Vec3(s[0], s[1], s[2]);
    rotation = toQuaternion(o[0], o[1], o[2]);
    return true;
}

unittest {
    Vec3 t, s;
    Quat q;
    // Identity, then a uniform scale of 2 with a translation.
    float[16] m = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    assert(toAffine(m, t, q, s));
    assert(t == Vec3(0, 0, 0) && q == Quat(0, 0, 0, 1) && s == Vec3(1, 1, 1));
    m = [2, 0, 0, 0, 0, 2, 0, 0, 0, 0, 2, 0, 1, 2, 3, 1];
    assert(toAffine(m, t, q, s));
    assert(t == Vec3(1, 2, 3) && q == Quat(0, 0, 0, 1) && s == Vec3(2, 2, 2));
    // 90 degrees around x (y -> z), as in rigged_simple's Z_UP node.
    m = [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1];
    assert(toAffine(m, t, q, s));
    import core.math : fabs;
    assert(fabs(q.x + 0.70710677f) < 1e-6f && fabs(q.w - 0.70710677f) < 1e-6f);
    // Degenerate: two null axes.
    m = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    assert(!toAffine(m, t, q, s));
}

unittest {
    assert(dot4(1, 2, 3, 4, 1, 2, 3, 4) == 30);
    assert(normalizeSafe4(Quat(0, 0, 0, 0), Quat(0, 0, 0, 1)) == Quat(0, 0, 0, 1));
    assert(normalizeSafe4(Quat(0, 0, 0, 2), Quat(0, 0, 0, 1)) == Quat(0, 0, 0, 1));
    // Order matters: dpps adds the pairs first, in float precision: (1e8 + 1) + (-1e8 + 1) is 0,
    // while a left-to-right sum would give 1.
    float a = 1e8f, b = 1.0f, c = -1e8f, d = 1.0f;
    assert(dot4(a, b, c, d, 1, 1, 1, 1) == 0);
}
