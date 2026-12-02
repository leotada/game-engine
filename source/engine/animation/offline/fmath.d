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

unittest {
    assert(dot4(1, 2, 3, 4, 1, 2, 3, 4) == 30);
    assert(normalizeSafe4(Quat(0, 0, 0, 0), Quat(0, 0, 0, 1)) == Quat(0, 0, 0, 1));
    assert(normalizeSafe4(Quat(0, 0, 0, 2), Quat(0, 0, 0, 1)) == Quat(0, 0, 0, 1));
    // Order matters: dpps adds the pairs first, in float precision: (1e8 + 1) + (-1e8 + 1) is 0,
    // while a left-to-right sum would give 1.
    float a = 1e8f, b = 1.0f, c = -1e8f, d = 1.0f;
    assert(dot4(a, b, c, d, 1, 1, 1, 1) == 0);
}
