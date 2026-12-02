// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/animation_optimizer.cc @ 744eb9d
/// Keyframe reduction for `RawAnimation`. The error a key removal introduces is measured in
/// model space at `distance` from the joint, scaled by the joint's hierarchy (its longest child
/// chain and accumulated parent scale), so the tolerance means "how far a skinned vertex can
/// move". Import-time only.
module engine.animation.offline.animation_optimizer;

import engine.animation.math.scalar : Quat, Vec3;
import engine.animation.offline.animation_builder : lerpRotation, lerpScale, lerpTranslation;
import engine.animation.offline.decimate;
import engine.animation.offline.fmath : sqrtf;
import engine.animation.offline.raw_animation;
import engine.animation.skeleton;

@safe:

struct OptimizerSetting {
    /// Maximum error allowed on the whole joint hierarchy (1 mm by default).
    float tolerance = 1e-3f;
    /// Distance from the joint at which the error is measured (10 cm by default).
    float distance = 1e-1f;
}

struct AnimationOptimizer {
    OptimizerSetting setting;
    /// Per-joint overrides, by joint index.
    OptimizerSetting[int] jointOverrides;

    /// Writes the reduced animation to `output`. Fails if `input` is invalid or its track count
    /// differs from the skeleton's joint count.
    bool optimize(ref const RawAnimation input, ref const Skeleton skeleton, out RawAnimation output) const pure nothrow {
        if (!input.validate()) return false;
        immutable numTracks = input.numTracks;
        if (numTracks != skeleton.numJoints) return false;

        auto specs = buildSpecs(input, skeleton);
        output.name = input.name;
        output.duration = input.duration;
        output.tracks = new RawJointTrack[numTracks];
        foreach (i; 0 .. numTracks) {
            const src = &input.tracks[i];
            immutable float jointLength = specs[i].length;
            immutable int parent = skeleton.parents[i];
            immutable float parentScale = parent != kNoParent ? specs[parent].scale : 1.0f;
            immutable float tolerance = specs[i].tolerance;

            // Translation is affected by the parent scale; rotation and scale affect children.
            const tadap = PositionAdapter(parentScale);
            output.tracks[i].translations = decimate(src.translations, tadap, tolerance);
            const radap = RotationAdapter(jointLength);
            output.tracks[i].rotations = decimate(src.rotations, radap, tolerance);
            const sadap = ScaleAdapter(jointLength);
            output.tracks[i].scales = decimate(src.scales, sadap, tolerance);
        }
        return output.validate();
    }

private:
    static struct Spec {
        float length = 0;    // longest hierarchy length below the joint
        float scale = 0;     // scale accumulated from the parents
        float tolerance = 0; // smallest tolerance below the joint
    }

    OptimizerSetting jointSetting(int joint) const pure nothrow {
        if (auto p = joint in jointOverrides) return *p;
        return setting;
    }

    Spec[] buildSpecs(ref const RawAnimation animation, ref const Skeleton skeleton) const pure nothrow {
        auto specs = new Spec[animation.tracks.length];
        // Forward (root to leaf): accumulated scale, own distance and tolerance.
        foreach (joint; 0 .. skeleton.numJoints) {
            immutable int parent = skeleton.parents[joint];
            auto spec = &specs[joint];
            float maxScale = 0.0f;
            const track = &animation.tracks[joint];
            if (track.scales.length != 0) {
                foreach (ref k; track.scales) {
                    immutable float e = fmax(fmax(absf(k.value.x), absf(k.value.y)), absf(k.value.z));
                    maxScale = fmax(maxScale, e);
                }
            } else {
                maxScale = 1.0f;
            }
            spec.scale = maxScale;
            if (parent != kNoParent) spec.scale *= specs[parent].scale;
            const s = jointSetting(joint);
            spec.length = s.distance * spec.scale;
            spec.tolerance = s.tolerance;
        }
        // Backward (leaf to root): parents take their most impacting child.
        for (int joint = skeleton.numJoints - 1; joint >= 0; --joint) {
            immutable int parent = skeleton.parents[joint];
            if (parent == kNoParent) continue;
            float maxLengthSq = 0.0f;
            foreach (ref k; animation.tracks[joint].translations) {
                maxLengthSq = fmax(maxLengthSq, k.value.x * k.value.x + k.value.y * k.value.y + k.value.z * k.value.z);
            }
            immutable float maxLength = sqrtf(maxLengthSq);
            const child = specs[joint];
            auto p = &specs[parent];
            p.length = fmax(p.length, child.length + maxLength * p.scale);
            p.tolerance = fmin(p.tolerance, child.tolerance);
        }
        return specs;
    }
}

private:

// Upstream math::Max / math::Min / std::abs.
float fmax(float a, float b) pure nothrow @nogc { return (b < a) ? a : b; }
float fmin(float a, float b) pure nothrow @nogc { return (a < b) ? a : b; }
float absf(float v) pure nothrow @nogc { return v < 0 ? -v : (v == 0 ? 0.0f : v); }

float length3(Vec3 v) pure nothrow @nogc { return sqrtf(v.x * v.x + v.y * v.y + v.z * v.z); }

float alphaOf(K)(ref const K l, ref const K r, ref const K ref_) pure nothrow @nogc {
    return (ref_.time - l.time) / (r.time - l.time);
}

struct PositionAdapter {
    float scale;
    bool decimable(ref const TranslationKey) const pure nothrow @nogc { return true; }
    TranslationKey lerp(ref const TranslationKey l, ref const TranslationKey r, ref const TranslationKey ref_) const pure nothrow @nogc {
        return TranslationKey(ref_.time, lerpTranslation(l.value, r.value, alphaOf(l, r, ref_)));
    }
    float distance(Vec3 a, Vec3 b) const pure nothrow @nogc {
        return length3(Vec3(a.x - b.x, a.y - b.y, a.z - b.z)) * scale;
    }
    static Vec3 identity() pure nothrow @nogc { return TranslationKey.identity(); }
}

struct RotationAdapter {
    float radius;
    bool decimable(ref const RotationKey) const pure nothrow @nogc { return true; }
    RotationKey lerp(ref const RotationKey l, ref const RotationKey r, ref const RotationKey ref_) const pure nothrow @nogc {
        return RotationKey(ref_.time, lerpRotation(l.value, r.value, alphaOf(l, r, ref_)));
    }
    // Distance between 2 points on a circle of `radius`, separated by the shortest angle between
    // the 2 quaternions.
    float distance(Quat a, Quat b) const pure nothrow @nogc {
        immutable float cosHalf = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
        immutable float sinHalf = sqrtf(1.0f - fmin(1.0f, cosHalf * cosHalf));
        return 2.0f * sinHalf * radius;
    }
    static Quat identity() pure nothrow @nogc { return RotationKey.identity(); }
}

struct ScaleAdapter {
    float length;
    bool decimable(ref const ScaleKey) const pure nothrow @nogc { return true; }
    ScaleKey lerp(ref const ScaleKey l, ref const ScaleKey r, ref const ScaleKey ref_) const pure nothrow @nogc {
        return ScaleKey(ref_.time, lerpScale(l.value, r.value, alphaOf(l, r, ref_)));
    }
    float distance(Vec3 a, Vec3 b) const pure nothrow @nogc {
        return length3(Vec3(a.x - b.x, a.y - b.y, a.z - b.z)) * length;
    }
    static Vec3 identity() pure nothrow @nogc { return ScaleKey.identity(); }
}

unittest {
    import engine.animation.clip : Animation, saveAnimation;
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.offline.animation_builder : buildAnimation;
    import engine.animation.offline.skeleton_builder : buildSkeleton;
    import engine.animation.testing : loadFixture, readRawCase;

    foreach (name; ["op_default", "op_noisy", "op_tight", "op_loose", "op_override", "op_chain",
                    "op_cesium_man"]) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        Skeleton skel;
        assert(buildSkeleton(c.skeleton, skel), name);
        AnimationOptimizer opt;
        opt.setting = OptimizerSetting(c.params[0], c.params[1]);
        for (size_t i = 2; i + 2 < c.params.length; i += 3) {
            opt.jointOverrides[cast(int) c.params[i]] = OptimizerSetting(c.params[i + 1], c.params[i + 2]);
        }
        RawAnimation optimized;
        assert(opt.optimize(c.animation, skel, optimized), name);
        Animation a;
        assert(buildAnimation(optimized, 0, a), name);
        OutputArchive o;
        saveAnimation(o, a);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
}

unittest {
    // Track count must match the skeleton.
    import engine.animation.offline.raw_skeleton;
    import engine.animation.offline.skeleton_builder : buildSkeleton;
    RawSkeleton rs;
    rs.roots = [RawJoint("a")];
    Skeleton skel;
    assert(buildSkeleton(rs, skel));
    RawAnimation a;
    a.tracks = new RawJointTrack[2];
    RawAnimation o;
    assert(!AnimationOptimizer().optimize(a, skel, o));
}
