// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// include/ozz/base/maths/internal/simd_math_ref-inl.h @ 744eb9d
/// Half-precision float conversion (IEEE 754 binary16), bit-compatible with upstream.
module engine.animation.math.half;

@safe pure nothrow @nogc:

private union FloatBits {
    uint u;
    float f;
}

/// Converts a float to binary16, rounding like upstream `FloatToHalf` (the SSE and reference
/// implementations agree): NaN becomes quiet NaN `0x7e00`, overflow clamps to infinity.
ushort floatToHalf(float value) {
    enum uint f32infty = 255u << 23;
    enum uint f16infty = 31u << 23;
    enum uint signMask = 0x80000000u;
    enum uint roundMask = ~0x00000fffu;
    immutable FloatBits magic = {u: 15u << 23};
    immutable FloatBits f = {f: value};
    immutable uint sign = f.u & signMask;
    immutable uint noSign = f.u & ~signMask;
    if (noSign >= f32infty) {
        return cast(ushort)(((noSign > f32infty) ? 0x7e00 : 0x7c00) | (sign >> 16));
    }
    immutable FloatBits rounded = {u: noSign & roundMask};
    immutable FloatBits exp = {f: rounded.f * magic.f};
    immutable uint reRounded = exp.u - roundMask;
    return cast(ushort)(((reRounded > f16infty ? f16infty : reRounded) >> 13) | (sign >> 16));
}

unittest {
    // Every finite half and infinity survives a round trip; NaNs become the quiet NaN.
    foreach (uint h; 0 .. 0x10000) {
        immutable e = (h >> 10) & 0x1f;
        immutable back = floatToHalf(halfToFloat(cast(ushort) h));
        if (e == 0x1f && (h & 0x3ff) != 0) assert((back & 0x7fff) == 0x7e00);
        else assert(back == h);
    }
    assert(floatToHalf(1.0f) == 0x3c00);
    assert(floatToHalf(-2.0f) == 0xc000);
    assert(floatToHalf(1e6f) == 0x7c00);   // overflow clamps to +inf
    assert(floatToHalf(-1e6f) == 0xfc00);
    assert(floatToHalf(1e-9f) == 0x0000);  // underflow to zero
    assert(floatToHalf(65519.0f) == 0x7bff); // rounds down to max half
    assert(floatToHalf(65520.0f) == 0x7c00); // rounds up to infinity
}

/// Converts a binary16 value to float. Denormals, infinities and NaN are preserved.
float halfToFloat(ushort h) {
    immutable FloatBits magic = {u: (254 - 15) << 23};
    immutable FloatBits infnan = {u: (127 + 16) << 23};
    immutable uint sign = h & 0x8000;
    FloatBits expMant = {u: (h & 0x7fffu) << 13};
    FloatBits adjust = {f: expMant.f * magic.f};
    immutable uint bits = (adjust.f >= infnan.f ? (adjust.u | (255u << 23)) : adjust.u)
        | (sign << 16);
    FloatBits r = {u: bits};
    return r.f;
}

unittest {
    assert(halfToFloat(0x0000) == 0.0f);
    assert(halfToFloat(0x3c00) == 1.0f);
    assert(halfToFloat(0xc000) == -2.0f);
    assert(halfToFloat(0x3800) == 0.5f);
    assert(halfToFloat(0x7bff) == 65504.0f);
    assert(halfToFloat(0x7c00) == float.infinity);
    assert(halfToFloat(0xfc00) == -float.infinity);
    assert(halfToFloat(0x7e00) != halfToFloat(0x7e00)); // NaN
    // Smallest denormal: 2^-24.
    assert(halfToFloat(0x0001) == 5.9604645e-8f);
}
