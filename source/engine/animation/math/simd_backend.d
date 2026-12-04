// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// include/ozz/base/maths/simd_math.h + internal/simd_math_{ref,sse}-inl.h @ 744eb9d
/// Shared implementation of the 4-wide math backends. `simd_ref` instantiates it with plain
/// per-lane arithmetic (deterministic, portable); `simd_vec` instantiates it with `core.simd`
/// `float4` arithmetic. The two expose the identical API, so the rest of the port is oblivious.
///
/// Vectorized in the `useVec` backend: add / sub / mul / div, madd, min / max, and the estimate
/// functions (`rcpps` / `rsqrtps` on x86_64 like upstream SSE). Bit manipulation and half-float
/// decoding stay per-lane (they are not hot once keys are cached by the sampler).
module engine.animation.math.simd_backend;

@safe:

mixin template SimdBackend(bool useVec) {
    import std.math : sqrt;
    import engine.animation.math.half : halfToFloat;
    static if (useVec) import core.simd;

    @safe pure nothrow @nogc:

    private union FloatBits {
        float f;
        int i;
    }

    private int bitsOf(float f) { FloatBits b = {f: f}; return b.i; }
    private float floatOf(int i) { FloatBits b = {i: i}; return b.f; }

    struct SimdInt4 {
        pure nothrow @nogc @safe:
        int x, y, z, w;

        static SimdInt4 load(int x, int y, int z, int w) { return SimdInt4(x, y, z, w); }
        static SimdInt4 load1(int v) { return SimdInt4(v, v, v, v); }

        // Lane masks (all bits set in the selected lanes).
        static SimdInt4 maskF000() { return SimdInt4(-1, 0, 0, 0); }
        static SimdInt4 mask0F00() { return SimdInt4(0, -1, 0, 0); }
        static SimdInt4 mask00F0() { return SimdInt4(0, 0, -1, 0); }
        static SimdInt4 mask000F() { return SimdInt4(0, 0, 0, -1); }
        static SimdInt4 maskSign() { return SimdInt4.load1(cast(int) 0x80000000); }

        ref inout(int) opIndex(size_t i) inout return {
            switch (i) {
                case 0: return x;
                case 1: return y;
                case 2: return z;
                default: return w;
            }
        }

        SimdInt4 opBinary(string op : "&")(SimdInt4 o) const { return SimdInt4(x & o.x, y & o.y, z & o.z, w & o.w); }
        SimdInt4 opBinary(string op : "|")(SimdInt4 o) const { return SimdInt4(x | o.x, y | o.y, z | o.z, w | o.w); }
        SimdInt4 opBinary(string op : "^")(SimdInt4 o) const { return SimdInt4(x ^ o.x, y ^ o.y, z ^ o.z, w ^ o.w); }
    }

    SimdInt4 shiftL(SimdInt4 v, int bits) {
        return SimdInt4(v.x << bits, v.y << bits, v.z << bits, v.w << bits);
    }

    struct SimdFloat4 {
        pure nothrow @nogc @safe:

        static if (useVec) {
            // The scalar view comes first so the default value is zero. (DMD hangs on a
            // `float4 v = [0, 0, 0, 0]` member initializer.)
            union {
                struct { float x = 0, y = 0, z = 0, w = 0; }
                float4 v;
            }
            this(float x, float y, float z, float w) { this.x = x; this.y = y; this.z = z; this.w = w; }
            this(float4 vec) { v = vec; }
        } else {
            float x = 0, y = 0, z = 0, w = 0;
        }

        static SimdFloat4 zero() { return SimdFloat4(0, 0, 0, 0); }
        static SimdFloat4 one() { return SimdFloat4(1, 1, 1, 1); }
        static SimdFloat4 load(float x, float y, float z, float w) { return SimdFloat4(x, y, z, w); }
        static SimdFloat4 load1(float v) {
            static if (useVec) { float4 r = v; return SimdFloat4(r); }
            else return SimdFloat4(v, v, v, v);
        }
        static SimdFloat4 fromInt(SimdInt4 v) { return SimdFloat4(v.x, v.y, v.z, v.w); }

        SimdFloat4 opBinary(string op)(SimdFloat4 o) const if (op == "+" || op == "-" || op == "*" || op == "/") {
            static if (useVec) {
                // Build the result in a named local: returning the constructor call directly makes
                // DMD 2.113 crash (SIGSEGV) under `-inline` when the inlined value is an argument of
                // a struct literal (e.g. `Col(a * b, ...)`). See docs/dmd-inline-crash.md.
                SimdFloat4 r;
                mixin("r.v = v " ~ op ~ " o.v;");
                return r;
            } else {
                mixin("return SimdFloat4(x " ~ op ~ " o.x, y " ~ op ~ " o.y, z " ~ op ~ " o.z, w " ~ op ~ " o.w);");
            }
        }
        SimdFloat4 opUnary(string op : "-")() const { return SimdFloat4(-x, -y, -z, -w); }

        ref inout(float) opIndex(size_t i) inout return {
            switch (i) {
                case 0: return x;
                case 1: return y;
                case 2: return z;
                default: return w;
            }
        }

        bool opEquals(const SimdFloat4 o) const { return x == o.x && y == o.y && z == o.z && w == o.w; }
    }

    /// `a * b + c`.
    SimdFloat4 madd(SimdFloat4 a, SimdFloat4 b, SimdFloat4 c) { return a * b + c; }

    SimdFloat4 max0(SimdFloat4 v) {
        return SimdFloat4(v.x > 0 ? v.x : 0, v.y > 0 ? v.y : 0, v.z > 0 ? v.z : 0, v.w > 0 ? v.w : 0);
    }

    SimdFloat4 max(SimdFloat4 a, SimdFloat4 b) {
        return SimdFloat4(a.x > b.x ? a.x : b.x, a.y > b.y ? a.y : b.y, a.z > b.z ? a.z : b.z, a.w > b.w ? a.w : b.w);
    }

    SimdFloat4 abs(SimdFloat4 v) {
        return SimdFloat4(v.x < 0 ? -v.x : v.x, v.y < 0 ? -v.y : v.y, v.z < 0 ? -v.z : v.z, v.w < 0 ? -v.w : v.w);
    }

    version (D_SIMD) enum bool hwEst = useVec;
    else version (LDC) {
        version (X86_64) enum bool hwEst = useVec; else enum bool hwEst = false;
    } else enum bool hwEst = false;
    static if (hwEst) {
        // x86_64: hardware estimates, like upstream's SSE backend (~12 bits).
        version (LDC) {
            import ldc.gccbuiltins_x86 : __builtin_ia32_rcpps, __builtin_ia32_rsqrtps;
            SimdFloat4 rcpEst(SimdFloat4 a) @trusted { return SimdFloat4(__builtin_ia32_rcpps(a.v)); }
            SimdFloat4 rsqrtEst(SimdFloat4 a) @trusted { return SimdFloat4(__builtin_ia32_rsqrtps(a.v)); }
        } else {
            SimdFloat4 rcpEst(SimdFloat4 a) @trusted { return SimdFloat4(cast(float4) __simd(XMM.RCPPS, a.v)); }
            SimdFloat4 rsqrtEst(SimdFloat4 a) @trusted { return SimdFloat4(cast(float4) __simd(XMM.RSQRTPS, a.v)); }
        }
        /// Estimate refined with one Newton-Raphson step (upstream `RSqrtEstNR`).
        SimdFloat4 rsqrtEstNR(SimdFloat4 a) {
            immutable e = rsqrtEst(a);
            return e * (SimdFloat4.load1(1.5f) - SimdFloat4.load1(0.5f) * a * e * e);
        }
    } else {
        /// Estimated reciprocal (exact here; 12-bit precision in upstream SSE).
        SimdFloat4 rcpEst(SimdFloat4 v) { return SimdFloat4(1 / v.x, 1 / v.y, 1 / v.z, 1 / v.w); }
        /// Estimated reciprocal square root.
        SimdFloat4 rsqrtEst(SimdFloat4 v) {
            return SimdFloat4(1 / sqrt(v.x), 1 / sqrt(v.y), 1 / sqrt(v.z), 1 / sqrt(v.w));
        }
        alias rsqrtEstNR = rsqrtEst;
    }

    /// Sign bit of each lane as an integer mask (0 or 0x80000000).
    SimdInt4 sign(SimdFloat4 v) {
        return SimdInt4(bitsOf(v.x) & 0x80000000, bitsOf(v.y) & 0x80000000,
                        bitsOf(v.z) & 0x80000000, bitsOf(v.w) & 0x80000000);
    }

    /// Bitwise operations between a float vector and an integer mask.
    SimdFloat4 xorBits(SimdFloat4 v, SimdInt4 m) {
        return SimdFloat4(floatOf(bitsOf(v.x) ^ m.x), floatOf(bitsOf(v.y) ^ m.y),
                          floatOf(bitsOf(v.z) ^ m.z), floatOf(bitsOf(v.w) ^ m.w));
    }
    SimdFloat4 orBits(SimdFloat4 v, SimdInt4 m) {
        return SimdFloat4(floatOf(bitsOf(v.x) | m.x), floatOf(bitsOf(v.y) | m.y),
                          floatOf(bitsOf(v.z) | m.z), floatOf(bitsOf(v.w) | m.w));
    }
    SimdFloat4 andBits(SimdFloat4 v, SimdInt4 m) {
        return SimdFloat4(floatOf(bitsOf(v.x) & m.x), floatOf(bitsOf(v.y) & m.y),
                          floatOf(bitsOf(v.z) & m.z), floatOf(bitsOf(v.w) & m.w));
    }
    SimdFloat4 andNotBits(SimdFloat4 v, SimdInt4 m) {
        return SimdFloat4(floatOf(bitsOf(v.x) & ~m.x), floatOf(bitsOf(v.y) & ~m.y),
                          floatOf(bitsOf(v.z) & ~m.z), floatOf(bitsOf(v.w) & ~m.w));
    }

    /// Four binary16 values (low 16 bits of each lane) to floats.
    SimdFloat4 halfToFloat4(SimdInt4 h) {
        return SimdFloat4(halfToFloat(cast(ushort)(h.x & 0xffff)), halfToFloat(cast(ushort)(h.y & 0xffff)),
                          halfToFloat(cast(ushort)(h.z & 0xffff)), halfToFloat(cast(ushort)(h.w & 0xffff)));
    }

    // `shuf!(a, b, c, d)(x, y)` = SHUFPS: result lanes are x[a], x[b], y[c], y[d] (a..d in 0..3).
    static if (useVec) {
        version (LDC) {
            import ldc.simd : shufflevector;
            enum bool hasShuffle = true;
            float4 shuf(int a, int b, int c, int d)(float4 x, float4 y) pure nothrow @nogc @safe {
                return shufflevector!(float4, a, b, c + 4, d + 4)(x, y);
            }
        } else version (D_SIMD) {
            enum bool hasShuffle = true;
            float4 shuf(int a, int b, int c, int d)(float4 x, float4 y) pure nothrow @nogc @trusted {
                return cast(float4) __simd(XMM.SHUFPS, x, y, cast(ubyte)(a | (b << 2) | (c << 4) | (d << 6)));
            }
        } else enum bool hasShuffle = false;
    } else enum bool hasShuffle = false;

    /// Upstream's `Transpose16x16`: `out[4*i + j][k] = in[4*j + k][i]`. With `in` holding 4 SoA
    /// matrix columns (4 component vectors each), `out` receives 4 AoS matrices (4 column vectors each).
    pragma(inline, true) void transpose16x16(const(SimdFloat4)[] input, SimdFloat4[] output) {
        assert(input.length >= 16 && output.length >= 16);
        static if (hasShuffle) {
            // Four register-only 4x4 transposes. Building rows lane by lane through memory makes
            // the following 16-byte loads miss store forwarding and costs ~10x.
            static foreach (j; 0 .. 4) {{
                auto a = input[j * 4 + 0].v, b = input[j * 4 + 1].v, c = input[j * 4 + 2].v, d = input[j * 4 + 3].v;
                auto t0 = shuf!(0, 1, 0, 1)(a, b), t1 = shuf!(2, 3, 2, 3)(a, b);
                auto t2 = shuf!(0, 1, 0, 1)(c, d), t3 = shuf!(2, 3, 2, 3)(c, d);
                output[0 * 4 + j] = SimdFloat4(shuf!(0, 2, 0, 2)(t0, t2));
                output[1 * 4 + j] = SimdFloat4(shuf!(1, 3, 1, 3)(t0, t2));
                output[2 * 4 + j] = SimdFloat4(shuf!(0, 2, 0, 2)(t1, t3));
                output[3 * 4 + j] = SimdFloat4(shuf!(1, 3, 1, 3)(t1, t3));
            }}
        } else {
            static foreach (i; 0 .. 4) {
                static foreach (j; 0 .. 4) {
                    output[i * 4 + j] = SimdFloat4(input[j * 4 + 0][i], input[j * 4 + 1][i],
                                                   input[j * 4 + 2][i], input[j * 4 + 3][i]);
                }
            }
        }
    }

    /// 4x4 matrix, four column vectors. Layout-compatible with `engine.math.Mat4` (column-major).
    struct Float4x4 {
        pure nothrow @nogc @safe:
        SimdFloat4[4] cols;

        static Float4x4 identity() {
            Float4x4 r;
            r.cols[0] = SimdFloat4(1, 0, 0, 0);
            r.cols[1] = SimdFloat4(0, 1, 0, 0);
            r.cols[2] = SimdFloat4(0, 0, 1, 0);
            r.cols[3] = SimdFloat4(0, 0, 0, 1);
            return r;
        }

        Float4x4 opBinary(string op : "*")(const Float4x4 b) const {
            Float4x4 r;
            static foreach (i; 0 .. 4) {
                static if (hasShuffle) {
                    // Broadcast each lane of b's column with a shuffle instead of a scalar round-trip.
                    r.cols[i] = cols[0] * SimdFloat4(shuf!(0, 0, 0, 0)(b.cols[i].v, b.cols[i].v))
                              + cols[1] * SimdFloat4(shuf!(1, 1, 1, 1)(b.cols[i].v, b.cols[i].v))
                              + cols[2] * SimdFloat4(shuf!(2, 2, 2, 2)(b.cols[i].v, b.cols[i].v))
                              + cols[3] * SimdFloat4(shuf!(3, 3, 3, 3)(b.cols[i].v, b.cols[i].v));
                } else {
                    r.cols[i] = cols[0] * SimdFloat4.load1(b.cols[i].x)
                              + cols[1] * SimdFloat4.load1(b.cols[i].y)
                              + cols[2] * SimdFloat4.load1(b.cols[i].z)
                              + cols[3] * SimdFloat4.load1(b.cols[i].w);
                }
            }
            return r;
        }
    }

    unittest {
        auto a = SimdFloat4.load(1, 2, 3, 4);
        auto b = SimdFloat4.load(4, 3, 2, 1);
        assert(a + b == SimdFloat4.load1(5));
        assert(a - b == SimdFloat4.load(-3, -1, 1, 3));
        assert(a * b == SimdFloat4.load(4, 6, 6, 4));
        assert(SimdFloat4.load(4, 9, 16, 25) / SimdFloat4.load(2, 3, 4, 5) == SimdFloat4.load(2, 3, 4, 5));
        assert(madd(a, b, SimdFloat4.one()) == SimdFloat4.load(5, 7, 7, 5));
        assert(max0(SimdFloat4.load(-1, 2, -0.5f, 3)) == SimdFloat4.load(0, 2, 0, 3));
        assert(max(a, b) == SimdFloat4.load(4, 3, 3, 4));
        assert(abs(SimdFloat4.load(-1, 2, -3, 4)) == SimdFloat4.load(1, 2, 3, 4));
        // Estimates are within ~12 bits of the exact value.
        import std.math : fabs;
        foreach (x; [0.25f, 1.0f, 3.7f, 100.0f]) {
            assert(fabs(rcpEst(SimdFloat4.load1(x)).x * x - 1) < 5e-4f);
            assert(fabs(rsqrtEst(SimdFloat4.load1(x)).y * sqrt(x) - 1) < 5e-4f);
            assert(fabs(rsqrtEstNR(SimdFloat4.load1(x)).z * sqrt(x) - 1) < 1e-5f);
        }
    }

    unittest {
        // Sign mask + xor flips only negative lanes' sign (used for shortest-path quaternions).
        auto v = SimdFloat4.load(-1, 2, -3, 4);
        auto s = sign(v);
        assert(s.x != 0 && s.y == 0 && s.z != 0 && s.w == 0);
        assert(xorBits(SimdFloat4.load(1, 1, 1, 1), s) == SimdFloat4.load(-1, 1, -1, 1));
        assert(andNotBits(SimdFloat4.load(1, 2, 3, 4), SimdInt4.maskF000()) == SimdFloat4.load(0, 2, 3, 4));
        assert(orBits(SimdFloat4.zero(), SimdInt4.maskSign()).x == -0.0f);
        assert(shiftL(SimdInt4.load1(1), 31) == SimdInt4.maskSign());
        // halfToFloat4 only looks at the low 16 bits.
        auto h = SimdInt4.load(0x3c00, 0xffff_c000, 0x3800, 0);
        assert(halfToFloat4(h) == SimdFloat4.load(1, -2, 0.5f, 0));
    }

    unittest {
        // transpose16x16: 4 SoA columns -> 4 AoS matrices.
        SimdFloat4[16] src;
        foreach (i; 0 .. 16) src[i] = SimdFloat4.load(i * 4, i * 4 + 1, i * 4 + 2, i * 4 + 3);
        SimdFloat4[16] dst;
        transpose16x16(src[], dst[]);
        assert(dst[0] == SimdFloat4.load(0, 4, 8, 12));
        assert(dst[1] == SimdFloat4.load(16, 20, 24, 28));
        assert(dst[4] == SimdFloat4.load(1, 5, 9, 13));
    }

    unittest {
        auto id = Float4x4.identity();
        auto m = Float4x4.identity();
        m.cols[3] = SimdFloat4(1, 2, 3, 1);
        assert((id * m).cols == m.cols);
        assert((m * id).cols == m.cols);
        assert((m * m).cols[3] == SimdFloat4(2, 4, 6, 1));
        static assert(Float4x4.sizeof == 64 && SimdFloat4.sizeof == 16);
    }
}
