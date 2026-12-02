// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/raw_track.cc, raw_track_utils.cc, track_builder.cc and
// track_optimizer.cc @ 744eb9d
/// Offline user-channel tracks (`RawTrack!T`): validation, sampling, keyframe reduction and
/// building of runtime `Track!T`. `T` is `float`, `Vec2`, `Vec3`, `Vec4` or `Quat`.
/// Import-time only.
module engine.animation.offline.raw_track;

import engine.animation.math.scalar : Quat, Vec2, Vec3, Vec4;
import engine.animation.offline.decimate;
import engine.animation.offline.fmath : sqrtf;
import engine.animation.track : Track;

@safe:

/// Interpolation from a key to the next (upstream `RawTrackInterpolation`).
enum RawTrackInterpolation : ubyte {
    step = 0,   /// the value is held until the next key
    linear = 1, /// the value is interpolated towards the next key
}

struct RawTrackKeyframe(T) {
    RawTrackInterpolation interpolation;
    float ratio = 0;
    T value;
}

struct RawTrack(T) {
    alias ValueType = T;
    alias Keyframe = RawTrackKeyframe!T;

    /// Keys with strictly increasing ratios in `[0, 1]`.
    Keyframe[] keyframes;
    string name;

    bool validate() const pure nothrow @nogc {
        float previous = -1.0f;
        foreach (ref k; keyframes) {
            if (k.ratio < 0.0f || k.ratio > 1.0f) return false;
            if (k.ratio <= previous) return false;
            previous = k.ratio;
        }
        return true;
    }
}

alias RawFloatTrack = RawTrack!float;
alias RawFloat2Track = RawTrack!Vec2;
alias RawFloat3Track = RawTrack!Vec3;
alias RawFloat4Track = RawTrack!Vec4;
alias RawQuaternionTrack = RawTrack!Quat;

/// Upstream `internal::TrackPolicy<T>` operations, in upstream's float evaluation order.
struct RawTrackPolicy(T) {
    pure nothrow @nogc:

    static T lerp(T a, T b, float f) {
        static if (is(T == float)) return (b - a) * f + a;
        else static if (is(T == Vec2)) return Vec2((b.x - a.x) * f + a.x, (b.y - a.y) * f + a.y);
        else static if (is(T == Vec3)) return Vec3((b.x - a.x) * f + a.x, (b.y - a.y) * f + a.y, (b.z - a.z) * f + a.z);
        else static if (is(T == Vec4))
            return Vec4((b.x - a.x) * f + a.x, (b.y - a.y) * f + a.y, (b.z - a.z) * f + a.z, (b.w - a.w) * f + a.w);
        else {
            // math::NLerp
            immutable float x = (b.x - a.x) * f + a.x, y = (b.y - a.y) * f + a.y;
            immutable float z = (b.z - a.z) * f + a.z, w = (b.w - a.w) * f + a.w;
            immutable float sq = x * x + y * y + z * z + w * w;
            immutable float inv = 1.0f / sqrtf(sq);
            return Quat(x * inv, y * inv, z * inv, w * inv);
        }
    }

    static float distance(T a, T b) {
        static if (is(T == float)) {
            immutable float d = a - b;
            return d < 0 ? -d : d;
        } else static if (is(T == Vec2)) {
            immutable float x = a.x - b.x, y = a.y - b.y;
            return sqrtf(x * x + y * y);
        } else static if (is(T == Vec3)) {
            immutable float x = a.x - b.x, y = a.y - b.y, z = a.z - b.z;
            return sqrtf(x * x + y * y + z * z);
        } else static if (is(T == Vec4)) {
            immutable float x = a.x - b.x, y = a.y - b.y, z = a.z - b.z, w = a.w - b.w;
            return sqrtf(x * x + y * y + z * z + w * w);
        } else {
            immutable float c = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
            immutable float ac = c < 0 ? -c : c;
            return 1.0f - (1.0f < ac ? 1.0f : ac); // 1 - Min(1, |cos|)
        }
    }

    static T identity() {
        static if (is(T == Quat)) return Quat(0, 0, 0, 1);
        else static if (is(T == float)) return 0.0f;
        else static if (is(T == Vec2)) return Vec2(0, 0);
        else static if (is(T == Vec3)) return Vec3(0, 0, 0);
        else return Vec4(0, 0, 0, 0);
    }
}

// --- Sampling (raw_track_utils) ----------------------------------------------------------------

/// Samples `track` at `ratio`; false if the track is invalid.
bool sampleTrack(T)(ref const RawTrack!T track, float ratio, out T value) pure nothrow @nogc {
    if (!track.validate()) return false;
    value = sampleKeys(track.keyframes, ratio);
    return true;
}

private T sampleKeys(T)(const(RawTrackKeyframe!T)[] keys, float ratio) pure nothrow @nogc {
    alias P = RawTrackPolicy!T;
    if (keys.length == 0) return P.identity();
    if (ratio <= keys[0].ratio) return keys[0].value;
    if (ratio >= keys[$ - 1].ratio) return keys[$ - 1].value;
    size_t lo = 0, hi = keys.length;
    while (lo < hi) { // std::lower_bound on ratio
        immutable mid = lo + (hi - lo) / 2;
        if (keys[mid].ratio < ratio) lo = mid + 1;
        else hi = mid;
    }
    const right = keys[lo];
    const left = keys[lo - 1];
    immutable float alpha = (ratio - left.ratio) / (right.ratio - left.ratio);
    if (left.interpolation == RawTrackInterpolation.step && alpha < 1.0f) return left.value;
    static if (is(T == Quat)) {
        Quat rq = right.value;
        if (left.value.x * rq.x + left.value.y * rq.y + left.value.z * rq.z + left.value.w * rq.w < 0.0f)
            rq = Quat(-rq.x, -rq.y, -rq.z, -rq.w);
        return P.lerp(left.value, rq, alpha);
    } else {
        return P.lerp(left.value, right.value, alpha);
    }
}

// --- Optimizer (track_optimizer) ---------------------------------------------------------------

private struct TrackAdapter(T) {
    alias K = RawTrackKeyframe!T;
    bool decimable(ref const K k) const pure nothrow @nogc { return k.interpolation != RawTrackInterpolation.step; }
    K lerp(ref const K l, ref const K r, ref const K ref_) const pure nothrow @nogc {
        immutable float alpha = (ref_.ratio - l.ratio) / (r.ratio - l.ratio);
        return K(ref_.interpolation, ref_.ratio, RawTrackPolicy!T.lerp(l.value, r.value, alpha));
    }
    float distance(T a, T b) const pure nothrow @nogc { return RawTrackPolicy!T.distance(a, b); }
    static T identity() pure nothrow @nogc { return RawTrackPolicy!T.identity(); }
}

/// Keyframe reduction within `tolerance` (value units; radians for quaternions).
bool optimizeTrack(T)(float tolerance, ref const RawTrack!T input, out RawTrack!T output) @trusted {
    if (!input.validate()) return false;
    static if (is(T == Quat)) {
        import core.stdc.math : cosf;
        tolerance = 1.0f - cosf(0.5f * tolerance);
    }
    output.name = input.name;
    const TrackAdapter!T adapter;
    output.keyframes = decimate(input.keyframes, adapter, tolerance);
    return output.validate();
}

// --- Builder (track_builder) -------------------------------------------------------------------

/// Builds the runtime track: keys at ratio 0 and 1 are added when missing, quaternions are
/// normalized and made shortest-path.
bool buildTrack(T)(ref const RawTrack!T input, out Track!T output) pure nothrow {
    if (!input.validate()) return false;
    alias K = RawTrackKeyframe!T;
    K[] keys;
    if (input.keyframes.length == 1) {
        keys ~= K(RawTrackInterpolation.linear, 0.0f, input.keyframes[0].value);
    } else if (input.keyframes.length >= 2) {
        if (input.keyframes[0].ratio != 0.0f)
            keys ~= K(RawTrackInterpolation.linear, 0.0f, input.keyframes[0].value);
        keys ~= input.keyframes;
        if (input.keyframes[$ - 1].ratio != 1.0f)
            keys ~= K(RawTrackInterpolation.linear, 1.0f, input.keyframes[$ - 1].value);
    }
    static if (is(T == Quat)) {
        foreach (i, ref k; keys) {
            k.value = normalizeSafe(k.value);
            if (i == 0) {
                if (k.value.w < 0.0f) k.value = negate(k.value);
            } else {
                const p = keys[i - 1].value;
                immutable float dot = k.value.x * p.x + k.value.y * p.y + k.value.z * p.z + k.value.w * p.w;
                if (dot < 0.0f) k.value = negate(k.value);
            }
        }
    }
    output.ratios = new float[keys.length];
    output.values = new T[keys.length];
    output.steps = new ubyte[(keys.length + 7) / 8];
    foreach (i, ref k; keys) {
        output.ratios[i] = k.ratio;
        output.values[i] = k.value;
        output.steps[i / 8] |= cast(ubyte)((k.interpolation == RawTrackInterpolation.step) << (i & 7));
    }
    output.name = input.name;
    return true;
}

private Quat negate(Quat q) pure nothrow @nogc { return Quat(-q.x, -q.y, -q.z, -q.w); }

/// Upstream scalar `NormalizeSafe(q, identity)`.
private Quat normalizeSafe(Quat q) pure nothrow @nogc {
    immutable float sq = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    if (sq == 0.0f) return Quat(0, 0, 0, 1);
    immutable float inv = 1.0f / sqrtf(sq);
    return Quat(q.x * inv, q.y * inv, q.z * inv, q.w * inv);
}

unittest {
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.track : saveTrack;
    import engine.animation.testing : loadFixture, readRawCase;

    static void check(T)(string name) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        RawTrack!T raw = c.track!T();
        if (c.params[0] != 0) {
            RawTrack!T optimized;
            assert(optimizeTrack!T(1e-3f, raw, optimized), name);
            raw = optimized;
        }
        Track!T t;
        assert(buildTrack(raw, t), name);
        OutputArchive o;
        saveTrack(o, t);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
    check!float("tr_float");
    check!Vec2("tr_float2");
    check!Vec3("tr_float3");
    check!Vec4("tr_float4");
    check!Quat("tr_quat");
    check!float("tr_float_single");
    check!float("tr_float_opt");
    check!Vec2("tr_float2_opt");
    check!Vec3("tr_float3_opt");
    check!Vec4("tr_float4_opt");
    check!Quat("tr_quat_opt");
    check!Vec3("tr_float3_empty");
}

unittest {
    RawFloatTrack t;
    t.keyframes = [RawTrackKeyframe!float(RawTrackInterpolation.step, 0, 1),
                   RawTrackKeyframe!float(RawTrackInterpolation.linear, 0.5f, 2),
                   RawTrackKeyframe!float(RawTrackInterpolation.linear, 1, 4)];
    float v;
    assert(sampleTrack(t, 0.25f, v) && v == 1);  // step holds
    assert(sampleTrack(t, 0.75f, v) && v == 3);  // linear
    t.keyframes[1].ratio = 0; // not strictly increasing
    assert(!sampleTrack(t, 0.5f, v));
}
