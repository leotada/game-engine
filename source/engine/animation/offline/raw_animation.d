// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/raw_animation.cc + include/ozz/animation/offline/raw_animation.h @ 744eb9d
/// Offline animation: per-joint tracks of time-stamped translation / rotation / scale keys, the
/// input of `buildAnimation`. Import-time only.
module engine.animation.offline.raw_animation;

import engine.animation.math.scalar : Quat, Vec3;
import engine.animation.skeleton : kMaxJoints;

@safe:

struct TranslationKey {
    float time = 0;
    Vec3 value;
    static Vec3 identity() pure nothrow @nogc { return Vec3(0, 0, 0); }
}

struct RotationKey {
    float time = 0;
    Quat value;
    static Quat identity() pure nothrow @nogc { return Quat(0, 0, 0, 1); }
}

struct ScaleKey {
    float time = 0;
    Vec3 value = Vec3(1, 1, 1);
    static Vec3 identity() pure nothrow @nogc { return Vec3(1, 1, 1); }
}

struct RawJointTrack {
    TranslationKey[] translations;
    RotationKey[] rotations;
    ScaleKey[] scales;

    /// Keys sorted by strictly increasing time, all within `[0, duration]`.
    bool validate(float duration) const pure nothrow @nogc {
        return validateKeys(translations, duration) && validateKeys(rotations, duration)
            && validateKeys(scales, duration);
    }
}

struct RawAnimation {
    /// Duration in seconds; must be > 0.
    float duration = 1;
    /// One track per skeleton joint, in skeleton order.
    RawJointTrack[] tracks;
    string name;

    int numTracks() const pure nothrow @nogc { return cast(int) tracks.length; }

    bool validate() const pure nothrow @nogc {
        if (duration <= 0.0f) return false;
        if (tracks.length > kMaxJoints) return false;
        foreach (ref t; tracks) {
            if (!t.validate(duration)) return false;
        }
        return true;
    }
}

private bool validateKeys(K)(const(K)[] keys, float duration) pure nothrow @nogc {
    float previous = -1.0f;
    foreach (ref k; keys) {
        if (k.time < 0.0f || k.time > duration) return false;
        if (k.time <= previous) return false;
        previous = k.time;
    }
    return true;
}

unittest {
    RawAnimation a;
    assert(a.validate());
    a.tracks = [RawJointTrack([TranslationKey(0, Vec3(1, 2, 3)), TranslationKey(1, Vec3(0, 0, 0))])];
    assert(a.validate());
    a.tracks[0].translations[1].time = 0; // not strictly increasing
    assert(!a.validate());
    a.tracks[0].translations[1].time = 2; // beyond duration
    assert(!a.validate());
    a.tracks[0].translations = null;
    a.duration = 0;
    assert(!a.validate());
}
