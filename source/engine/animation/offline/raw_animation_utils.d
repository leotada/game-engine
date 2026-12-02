// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/raw_animation_utils.cc @ 744eb9d
/// Sampling helpers for `RawAnimation` (offline only; runtime sampling uses `SamplingJob`).
module engine.animation.offline.raw_animation_utils;

import engine.animation.math.scalar : Quat, Transform, Vec3;
import engine.animation.offline.animation_builder : lerpRotation, lerpScale, lerpTranslation;
import engine.animation.offline.raw_animation;

@safe:

/// Samples one component track at `time`: identity with no key, clamped outside the keys,
/// interpolated between the two surrounding keys otherwise.
auto sampleComponent(alias lerp, K)(const(K)[] keys, float time) pure nothrow @nogc {
    if (keys.length == 0) return K.identity();
    if (time <= keys[0].time) return keys[0].value;
    if (time >= keys[$ - 1].time) return keys[$ - 1].value;
    // std::lower_bound on key time.
    size_t lo = 0, hi = keys.length;
    while (lo < hi) {
        immutable mid = lo + (hi - lo) / 2;
        if (keys[mid].time < time) lo = mid + 1;
        else hi = mid;
    }
    const right = keys[lo];
    const left = keys[lo - 1];
    immutable float alpha = (time - left.time) / (right.time - left.time);
    return lerp(left.value, right.value, alpha);
}

/// Samples a joint track at `time` without validating it.
Transform sampleTrack(ref const RawJointTrack track, float time) pure nothrow @nogc {
    Transform t;
    t.translation = sampleComponent!lerpTranslation(track.translations, time);
    t.rotation = sampleComponent!lerpRotation(track.rotations, time);
    t.scale = sampleComponent!lerpScale(track.scales, time);
    return t;
}

/// Samples every track of `animation` at `time` into `transforms` (extra entries get identity).
/// Returns false if the animation is invalid or `transforms` is too small.
bool sampleAnimation(ref const RawAnimation animation, float time, Transform[] transforms) pure nothrow @nogc {
    if (!animation.validate()) return false;
    if (animation.tracks.length > transforms.length) return false;
    foreach (i, ref t; animation.tracks) transforms[i] = sampleTrack(t, time);
    foreach (i; animation.tracks.length .. transforms.length) transforms[i] = Transform.init;
    return true;
}

/// Sorted union of every key time of the given joints' tracks (all tracks by default).
float[] extractTimePoints(ref const RawAnimation animation, const(int)[] joints = null) pure nothrow {
    import std.algorithm.iteration : uniq;
    import std.algorithm.sorting : sort;
    import std.array : array;

    float[] times;
    void add(int i) {
        auto t = &animation.tracks[i];
        foreach (ref k; t.translations) times ~= k.time;
        foreach (ref k; t.rotations) times ~= k.time;
        foreach (ref k; t.scales) times ~= k.time;
        sort(times);
        times = times.uniq.array;
    }
    if (joints is null) {
        foreach (i; 0 .. animation.numTracks) add(i);
    } else {
        foreach (i; joints) add(i);
    }
    return times;
}

/// Evenly spaced sampling times over `[0, duration]` at `frequency` Hz, the last one clamped to
/// `duration` (upstream `FixedRateSamplingTime`).
struct FixedRateSamplingTime {
    float duration;
    float period;
    size_t numKeys;

    this(float duration, float frequency) pure nothrow @nogc @trusted {
        import core.stdc.math : ceilf;
        this.duration = duration;
        this.period = 1.0f / frequency;
        this.numKeys = cast(size_t) ceilf(1.0f + duration * frequency);
    }

    float time(size_t key) const pure nothrow @nogc {
        immutable float t = cast(float) key * period;
        return (t < duration) ? t : duration; // math::Min
    }
}

unittest {
    auto f = FixedRateSamplingTime(1.0f, 30.0f);
    assert(f.numKeys == 31);
    assert(f.time(0) == 0 && f.time(30) == 1.0f && f.time(31) == 1.0f);
}

unittest {
    RawJointTrack t;
    t.translations = [TranslationKey(0, Vec3(0, 0, 0)), TranslationKey(1, Vec3(2, 4, 6))];
    t.rotations = [RotationKey(0.5f, Quat(0, 0, 1, 0))];
    auto s = sampleTrack(t, 0.5f);
    assert(s.translation == Vec3(1, 2, 3));
    assert(s.rotation == Quat(0, 0, 1, 0));
    assert(s.scale == Vec3(1, 1, 1));
    assert(sampleTrack(t, -1).translation == Vec3(0, 0, 0));
    assert(sampleTrack(t, 5).translation == Vec3(2, 4, 6));

    RawAnimation a;
    a.tracks = [t];
    assert(extractTimePoints(a) == [0.0f, 0.5f, 1.0f]);
    Transform[2] out_;
    assert(sampleAnimation(a, 0.25f, out_[]));
    assert(out_[1] == Transform.init);
}
