/// Deterministic `@nogc pure nothrow` POD PRNG (`Pcg32` / `Rng`).
module engine.core.rng;

import engine.core.pod : isPod;

@safe:

/// Canonical 32-bit PCG-XSH-RR generator (64-bit state, odd 64-bit increment).
struct Pcg32 {
    ulong state = 0x853c_49e6_748f_ea9bUL;
    ulong inc   = 0xda3e_39cb_94b9_5bdbUL;

    /// Seed the generator from `seed` and stream selector `stream`.
    static Pcg32 fromSeed(ulong seed, ulong stream = 54) pure nothrow @nogc {
        Pcg32 rng;
        rng.state = 0;
        rng.inc = (stream << 1) | 1UL;
        rng.nextU32();
        rng.state += seed;
        rng.nextU32();
        return rng;
    }

    /// Return the next uniformly distributed 32-bit unsigned integer.
    uint nextU32() pure nothrow @nogc {
        immutable ulong oldstate = state;
        state = oldstate * 6_364_136_223_846_793_005UL + inc;
        immutable uint xorshifted = cast(uint)(((oldstate >> 18) ^ oldstate) >> 27);
        immutable uint rot = cast(uint)(oldstate >> 59);
        return (xorshifted >> rot) | (xorshifted << ((-rot) & 31));
    }

    /// Return a uniformly distributed integer in `[0, bound)` without modulo bias.
    uint nextBounded(uint bound) pure nothrow @nogc {
        if (bound <= 1) return 0;
        immutable uint threshold = (-bound) % bound;
        while (true) {
            immutable uint r = nextU32();
            if (r >= threshold)
                return r % bound;
        }
    }

    /// Return a uniformly distributed float in `[0, 1)`.
    float nextF32() pure nothrow @nogc {
        // 24 mantissa bits -> exact dyadic multiple in [0, 1).
        return cast(float)(nextU32() >> 8) * (1.0f / 16_777_216.0f);
    }

    /// Return a uniformly distributed float in `[lo, hi]`.
    float range(float lo, float hi) pure nothrow @nogc {
        if (hi <= lo) return lo;
        return lo + nextF32() * (hi - lo);
    }

    /// Return a uniformly distributed integer in the inclusive range `[lo, hi]`.
    int rangeInt(int lo, int hi) pure nothrow @nogc {
        if (hi <= lo) return lo;
        immutable ulong span = cast(ulong)(cast(long) hi - cast(long) lo) + 1UL;
        if (span > uint.max) {
            // Full 32-bit span (e.g. int.min .. int.max).
            while (true) {
                immutable ulong r = (cast(ulong) nextU32() << 32) | nextU32();
                immutable ulong limit = ulong.max - (ulong.max % span);
                if (r < limit)
                    return cast(int)(cast(long) lo + cast(long)(r % span));
            }
        }
        return cast(int)(cast(long) lo + cast(long) nextBounded(cast(uint) span));
    }

    /// Return `true` with probability `p` clamped to `[0, 1]`.
    bool chance(float p) pure nothrow @nogc {
        if (p <= 0.0f) return false;
        if (p >= 1.0f) return true;
        return nextF32() < p;
    }
}

/// Engine-standard deterministic POD random number generator wrapping `Pcg32`.
struct Rng {
    Pcg32 core;

    static Rng fromSeed(ulong seed, ulong stream = 54) pure nothrow @nogc {
        Rng r;
        r.core = Pcg32.fromSeed(seed, stream);
        return r;
    }

    uint nextU32() pure nothrow @nogc { return core.nextU32(); }
    uint nextBounded(uint bound) pure nothrow @nogc { return core.nextBounded(bound); }
    float nextF32() pure nothrow @nogc { return core.nextF32(); }
    float range(float lo, float hi) pure nothrow @nogc { return core.range(lo, hi); }
    int rangeInt(int lo, int hi) pure nothrow @nogc { return core.rangeInt(lo, hi); }
    bool chance(float p) pure nothrow @nogc { return core.chance(p); }
}

static assert(isPod!Pcg32);
static assert(isPod!Rng);

@("rng: PCG32 official test vectors and POD/range invariants")
@safe pure nothrow @nogc unittest {
    // Official PCG32 test vector: seed=42, seq=54
    auto pcg = Pcg32.fromSeed(42, 54);
    assert(pcg.nextU32() == 0xa15c02b7u);
    assert(pcg.nextU32() == 0x7b47f409u);
    assert(pcg.nextU32() == 0xba1d3330u);
    assert(pcg.nextU32() == 0x83d2f293u);
    assert(pcg.nextU32() == 0xbfa4784bu);
    assert(pcg.nextU32() == 0xcbed606eu);

    // Determinism across identical seeds and divergence across different seeds
    auto a = Rng.fromSeed(1337);
    auto b = Rng.fromSeed(1337);
    auto c = Rng.fromSeed(1338);
    bool anyDiff = false;
    foreach (_; 0 .. 16) {
        immutable va = a.nextU32();
        immutable vb = b.nextU32();
        immutable vc = c.nextU32();
        assert(va == vb);
        if (va != vc) anyDiff = true;
    }
    assert(anyDiff);

    // Float and integer range invariants
    auto r = Rng.fromSeed(99);
    foreach (_; 0 .. 256) {
        immutable f = r.nextF32();
        assert(f >= 0.0f && f < 1.0f);
        immutable rf = r.range(-3.5f, 7.25f);
        assert(rf >= -3.5f && rf <= 7.25f);
        immutable ri = r.rangeInt(-4, 6);
        assert(ri >= -4 && ri <= 6);
        assert(!r.chance(0.0f));
        assert(r.chance(1.0f));
    }
    assert(r.rangeInt(5, 5) == 5);
    assert(r.rangeInt(5, 2) == 5);
    assert(r.range(3.0f, 1.0f) == 3.0f);
}
