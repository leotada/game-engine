// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/motion_extractor.cc @ 744eb9d
/// Root-motion extraction: turns a root joint's movement into a position track and a rotation
/// track (for `MotionBlendingJob`), and optionally removes ("bakes") it from the animation so the
/// character animates in place. Import-time only.
module engine.animation.offline.motion_extractor;

import engine.animation.math.scalar : Quat, Transform, Vec3;
import engine.animation.offline.additive_builder : restPoseTransforms;
import engine.animation.offline.raw_animation;
import engine.animation.offline.raw_track;
import engine.animation.offline.settings : MotionReference;
import engine.animation.skeleton;

@safe:

struct MotionExtractor {
    /// Extraction settings of one motion component.
    static struct Settings {
        bool x, y, z;              /// components to extract (for rotation: pitch, yaw, roll axes)
        MotionReference reference; /// pose the motion is measured from
        bool bake;                 /// remove the extracted motion from the animation
        bool loop;                 /// spread the begin/end difference so the motion loops
    }

    int rootJoint = 0;
    /// Upstream defaults: XZ position, yaw rotation, both relative to the skeleton and baked.
    Settings positionSettings = Settings(true, false, true, MotionReference.skeleton, true, false);
    Settings rotationSettings = Settings(false, true, false, MotionReference.skeleton, true, false);

    /// Extracts the motion of `input`'s root joint into `position` / `rotation` and writes the
    /// (possibly baked) animation to `output`.
    bool extract(ref const RawAnimation input, ref const Skeleton skeleton, ref RawFloat3Track position,
                 ref RawQuaternionTrack rotation, out RawAnimation output) const @trusted {
        if (input.numTracks != skeleton.numJoints) return false;
        if (rootJoint < 0 || rootJoint >= skeleton.numJoints) return false;
        if (!input.validate()) return false;

        output = deepCopy(input);
        const inputTrack = &input.tracks[rootJoint];
        auto outputTrack = &output.tracks[rootJoint];

        // Extraction reference.
        Transform reference;
        {
            const skel = restPoseTransforms(skeleton)[rootJoint];
            final switch (positionSettings.reference) {
                case MotionReference.skeleton: reference.translation = skel.translation; break;
                case MotionReference.animation:
                    if (inputTrack.translations.length) reference.translation = inputTrack.translations[0].value;
                    break;
                case MotionReference.absolute: break;
            }
            final switch (rotationSettings.reference) {
                case MotionReference.skeleton: reference.rotation = skel.rotation; break;
                case MotionReference.animation:
                    if (inputTrack.rotations.length) reference.rotation = inputTrack.rotations[0].value;
                    break;
                case MotionReference.absolute: break;
            }
        }

        immutable float duration = input.duration;
        // Masks are multiplied in (not selected), as upstream does: 0 * -v gives -0.
        immutable Vec3 pmask = Vec3(1.0f * positionSettings.x, 1.0f * positionSettings.y, 1.0f * positionSettings.z);
        position.keyframes = null;
        foreach (ref k; inputTrack.translations) {
            const d = sub(k.value, reference.translation);
            position.keyframes ~= RawTrackKeyframe!Vec3(RawTrackInterpolation.linear, k.time / duration,
                                                        Vec3(d.x * pmask.x, d.y * pmask.y, d.z * pmask.z));
        }
        // Euler is (yaw, pitch, roll): the rotation mask swaps x and y.
        immutable Vec3 rmask = Vec3(1.0f * rotationSettings.y, 1.0f * rotationSettings.x, 1.0f * rotationSettings.z);
        rotation.keyframes = null;
        foreach (ref k; inputTrack.rotations) {
            const e = toEuler(mul(k.value, conjugate(reference.rotation)));
            rotation.keyframes ~= RawTrackKeyframe!Quat(RawTrackInterpolation.linear, k.time / duration,
                                                        fromEuler(Vec3(e.x * rmask.x, e.y * rmask.y, e.z * rmask.z)));
        }

        // Bake.
        if (rotationSettings.bake) {
            foreach (i, ref k; outputTrack.rotations) k.value = mul(conjugate(rotation.keyframes[i].value), k.value);
        }
        if (positionSettings.bake) {
            foreach (i, ref k; outputTrack.translations) k.value = sub(k.value, position.keyframes[i].value);
        }

        // Loop: spread the begin/end difference over the whole duration.
        if (rotationSettings.loop && rotation.keyframes.length >= 2) {
            auto keys = rotation.keyframes;
            const delta = mul(keys[0].value, conjugate(keys[$ - 1].value));
            foreach (i, ref k; keys) {
                immutable float alpha = cast(float) i / (keys.length - 1.0f);
                k.value = mul(nlerp(Quat(0, 0, 0, 1), delta, alpha), k.value);
            }
        }
        if (positionSettings.loop && position.keyframes.length >= 2) {
            auto keys = position.keyframes;
            const delta = sub(keys[0].value, keys[$ - 1].value);
            foreach (i, ref k; keys) {
                immutable float alpha = cast(float) i / (keys.length - 1.0f);
                k.value = Vec3(delta.x * alpha + k.value.x, delta.y * alpha + k.value.y, delta.z * alpha + k.value.z);
            }
        }

        // Root rotation is applied before the joint translation once motion is applied, so the
        // baked translations are expressed in the motion rotation's frame.
        if (rotationSettings.bake) {
            foreach (i, ref k; outputTrack.translations) {
                Quat motionQ;
                if (!sampleTrack(rotation, position.keyframes[i].ratio, motionQ)) return false;
                k.value = transformVector(conjugate(motionQ), k.value);
            }
        }

        return position.validate() && rotation.validate() && output.validate();
    }
}

private:

RawAnimation deepCopy(ref const RawAnimation a) pure nothrow {
    RawAnimation r;
    r.name = a.name;
    r.duration = a.duration;
    r.tracks = new RawJointTrack[a.tracks.length];
    foreach (i, ref t; a.tracks) {
        r.tracks[i].translations = t.translations.dup;
        r.tracks[i].rotations = t.rotations.dup;
        r.tracks[i].scales = t.scales.dup;
    }
    return r;
}

Vec3 sub(Vec3 a, Vec3 b) pure nothrow @nogc { return Vec3(a.x - b.x, a.y - b.y, a.z - b.z); }
Quat conjugate(Quat q) pure nothrow @nogc { return Quat(-q.x, -q.y, -q.z, q.w); }

Quat mul(Quat a, Quat b) pure nothrow @nogc {
    return Quat(a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
                a.w * b.y + a.y * b.w + a.z * b.x - a.x * b.z,
                a.w * b.z + a.z * b.w + a.x * b.y - a.y * b.x,
                a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z);
}

Quat nlerp(Quat a, Quat b, float f) pure nothrow @nogc { return RawTrackPolicy!Quat.lerp(a, b, f); }

Vec3 transformVector(Quat q, Vec3 v) pure nothrow @nogc {
    immutable Vec3 a = Vec3(q.y * v.z - q.z * v.y + v.x * q.w,
                            q.z * v.x - q.x * v.z + v.y * q.w,
                            q.x * v.y - q.y * v.x + v.z * q.w);
    immutable Vec3 b = Vec3(q.y * a.z - q.z * a.y, q.z * a.x - q.x * a.z, q.x * a.y - q.y * a.x);
    return Vec3(v.x + b.x + b.x, v.y + b.y + b.y, v.z + b.z + b.z);
}

/// Upstream `ToEuler`: (yaw, pitch, roll).
Vec3 toEuler(Quat q) @trusted nothrow @nogc {
    import core.stdc.math : asinf, atan2f;
    enum uint kPi2Bits = 0x3fc90fdb; // kPi_2 as float
    immutable uint bits = kPi2Bits;
    immutable float kPi_2 = *cast(const(float)*) &bits;

    immutable float sqw = q.w * q.w, sqx = q.x * q.x, sqy = q.y * q.y, sqz = q.z * q.z;
    immutable float unit = sqx + sqy + sqz + sqw;
    immutable float test = q.x * q.y + q.z * q.w;
    if (test > 0.499f * unit) return Vec3(2.0f * atan2f(q.x, q.w), kPi_2, 0);
    if (test < -0.499f * unit) return Vec3(-2.0f * atan2f(q.x, q.w), -kPi_2, 0);
    return Vec3(atan2f(2.0f * q.y * q.w - 2.0f * q.x * q.z, sqx - sqy - sqz + sqw),
                asinf(2.0f * test / unit),
                atan2f(2.0f * q.x * q.w - 2.0f * q.y * q.z, -sqx + sqy - sqz + sqw));
}

/// Upstream `Quaternion::FromEuler((yaw, pitch, roll))`.
Quat fromEuler(Vec3 ypr) @trusted nothrow @nogc {
    import core.stdc.math : cosf, sinf;
    immutable float hy = ypr.x * 0.5f, hp = ypr.y * 0.5f, hr = ypr.z * 0.5f;
    immutable float c1 = cosf(hy), s1 = sinf(hy);
    immutable float c2 = cosf(hp), s2 = sinf(hp);
    immutable float c3 = cosf(hr), s3 = sinf(hr);
    immutable float c1c2 = c1 * c2, s1s2 = s1 * s2;
    return Quat(c1c2 * s3 + s1s2 * c3, s1 * c2 * c3 + c1 * s2 * s3, c1 * s2 * c3 - s1 * c2 * s3,
                c1c2 * c3 - s1s2 * s3);
}

unittest {
    import engine.animation.clip : Animation, saveAnimation;
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.offline.animation_builder : buildAnimation;
    import engine.animation.offline.skeleton_builder : buildSkeleton;
    import engine.animation.testing : loadFixture, readRawCase;
    import engine.animation.track : Float3Track, QuaternionTrack, saveTrack;

    foreach (name; ["mo_default", "mo_nobake_loop", "mo_absolute", "mo_animation"]) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        Skeleton skel;
        assert(buildSkeleton(c.skeleton, skel), name);
        MotionExtractor ex;
        ex.rootJoint = cast(int) c.params[0];
        static MotionExtractor.Settings settings(const(float)[] p) {
            return MotionExtractor.Settings(p[0] != 0, p[1] != 0, p[2] != 0, cast(MotionReference) cast(int) p[3],
                                            p[4] != 0, p[5] != 0);
        }
        ex.positionSettings = settings(c.params[1 .. 7]);
        ex.rotationSettings = settings(c.params[7 .. 13]);
        RawFloat3Track pos;
        RawQuaternionTrack rot;
        RawAnimation baked;
        assert(ex.extract(c.animation, skel, pos, rot, baked), name);
        Animation a;
        Float3Track pt;
        QuaternionTrack rt;
        assert(buildAnimation(baked, 0, a) && buildTrack(pos, pt) && buildTrack(rot, rt), name);
        OutputArchive o;
        saveAnimation(o, a);
        saveTrack(o, pt);
        saveTrack(o, rt);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
}
