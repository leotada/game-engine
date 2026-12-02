// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/additive_animation_builder.cc @ 744eb9d
/// Builds delta ("additive") animations for `BlendingJob` additive layers: every key becomes the
/// difference to a reference pose, either each track's first key or a given pose (typically the
/// skeleton rest pose). Import-time only.
module engine.animation.offline.additive_builder;

import engine.animation.math.scalar : Quat, Transform, Vec3;
import engine.animation.math.simd : SimdFloat4;
import engine.animation.offline.raw_animation;
import engine.animation.skeleton;

@safe:

/// Delta animation against each track's first key (upstream `AdditiveAnimationBuilder(input)`).
bool buildAdditive(ref const RawAnimation input, out RawAnimation output) pure nothrow {
    if (!input.validate()) return false;
    output.name = input.name;
    output.duration = input.duration;
    output.tracks = new RawJointTrack[input.tracks.length];
    foreach (i, ref t; input.tracks) {
        immutable Vec3 refT = t.translations.length ? t.translations[0].value : Vec3(0, 0, 0);
        immutable Quat refR = t.rotations.length ? t.rotations[0].value : Quat(0, 0, 0, 1);
        immutable Vec3 refS = t.scales.length ? t.scales[0].value : Vec3(1, 1, 1);
        makeDeltas(t, Transform(refT, refR, refS), output.tracks[i]);
    }
    return output.validate();
}

/// Delta animation against `referencePose` (one transform per track at least).
bool buildAdditive(ref const RawAnimation input, const(Transform)[] referencePose, out RawAnimation output) pure nothrow {
    if (!input.validate()) return false;
    if (input.tracks.length > referencePose.length) return false;
    output.name = input.name;
    output.duration = input.duration;
    output.tracks = new RawJointTrack[input.tracks.length];
    foreach (i, ref t; input.tracks) makeDeltas(t, referencePose[i], output.tracks[i]);
    return output.validate();
}

/// The skeleton rest pose as one `Transform` per joint (upstream `SkeletonRestPoseSoAToAoS`).
Transform[] restPoseTransforms(ref const Skeleton skeleton) pure nothrow {
    static float lane(SimdFloat4 v, size_t i) pure nothrow @nogc {
        final switch (i) {
            case 0: return v.x;
            case 1: return v.y;
            case 2: return v.z;
            case 3: return v.w;
        }
    }
    auto result = new Transform[skeleton.numJoints];
    foreach (j, ref t; result) {
        const soa = skeleton.restPoses[j / 4];
        immutable l = j & 3;
        t.translation = Vec3(lane(soa.translation.x, l), lane(soa.translation.y, l), lane(soa.translation.z, l));
        t.rotation = Quat(lane(soa.rotation.x, l), lane(soa.rotation.y, l), lane(soa.rotation.z, l),
                          lane(soa.rotation.w, l));
        t.scale = Vec3(lane(soa.scale.x, l), lane(soa.scale.y, l), lane(soa.scale.z, l));
    }
    return result;
}

private:

void makeDeltas(ref const RawJointTrack src, Transform reference, ref RawJointTrack dst) pure nothrow {
    foreach (ref k; src.translations) dst.translations ~= TranslationKey(k.time, deltaTranslation(reference.translation, k.value));
    foreach (ref k; src.rotations) dst.rotations ~= RotationKey(k.time, deltaRotation(reference.rotation, k.value));
    foreach (ref k; src.scales) dst.scales ~= ScaleKey(k.time, deltaScale(reference.scale, k.value));
}

Vec3 deltaTranslation(Vec3 r, Vec3 v) pure nothrow @nogc { return Vec3(v.x - r.x, v.y - r.y, v.z - r.z); }
Vec3 deltaScale(Vec3 r, Vec3 v) pure nothrow @nogc { return Vec3(v.x / r.x, v.y / r.y, v.z / r.z); }

/// `Conjugate(r) * v`, with upstream's scalar quaternion product.
Quat deltaRotation(Quat r, Quat v) pure nothrow @nogc {
    immutable Quat a = Quat(-r.x, -r.y, -r.z, r.w);
    return Quat(a.w * v.x + a.x * v.w + a.y * v.z - a.z * v.y,
                a.w * v.y + a.y * v.w + a.z * v.x - a.x * v.z,
                a.w * v.z + a.z * v.w + a.x * v.y - a.y * v.x,
                a.w * v.w - a.x * v.x - a.y * v.y - a.z * v.z);
}

unittest {
    import engine.animation.clip : Animation, saveAnimation;
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.offline.animation_builder : buildAnimation;
    import engine.animation.offline.raw_skeleton : iterateJointsDF, RawJoint;
    import engine.animation.testing : loadFixture, readRawCase;

    foreach (name; ["ad_animation", "ad_skeleton"]) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        RawAnimation additive;
        if (c.params[0] != 0) {
            // The oracle takes the raw skeleton's transforms, depth-first.
            Transform[] pose;
            iterateJointsDF(c.skeleton, (ref const RawJoint j, int) { pose ~= j.transform; });
            assert(buildAdditive(c.animation, pose, additive), name);
        } else {
            assert(buildAdditive(c.animation, additive), name);
        }
        Animation a;
        assert(buildAnimation(additive, 0, a), name);
        OutputArchive o;
        saveAnimation(o, a);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
}

unittest {
    // Too short a reference pose is rejected; first-key deltas start at identity.
    RawAnimation in_;
    in_.tracks = new RawJointTrack[2];
    in_.tracks[0].translations = [TranslationKey(0, Vec3(1, 2, 3)), TranslationKey(1, Vec3(2, 2, 3))];
    RawAnimation out_;
    assert(!buildAdditive(in_, [Transform.init], out_));
    assert(buildAdditive(in_, out_));
    assert(out_.tracks[0].translations[0].value == Vec3(0, 0, 0));
    assert(out_.tracks[0].translations[1].value == Vec3(1, 0, 0));
}
