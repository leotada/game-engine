// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/skeleton_builder.cc @ 744eb9d
/// Builds a runtime `Skeleton` from a `RawSkeleton`: joints in depth-first order, parents,
/// names and SoA rest poses (rotations normalized like upstream). Import-time only.
module engine.animation.offline.skeleton_builder;

import engine.animation.math.scalar : Quat, Transform;
import engine.animation.math.simd : SimdFloat4;
import engine.animation.math.soa : SoaTransform;
import engine.animation.offline.fmath : normalizeSafe4;
import engine.animation.offline.raw_skeleton;
import engine.animation.skeleton;

@safe:

/// Returns false if `raw` is invalid (more than `kMaxJoints` joints).
bool buildSkeleton(ref const RawSkeleton raw, out Skeleton skeleton) pure nothrow {
    if (!raw.validate()) return false;
    immutable numJoints = raw.numJoints();

    auto parents = new short[numJoints];
    auto names = new const(char)[][numJoints];
    auto transforms = new Transform[numJoints];
    int i = 0;
    iterateJointsDF(raw, (ref const RawJoint j, int parent) {
        parents[i] = cast(short) parent;
        names[i] = j.name;
        transforms[i] = j.transform;
        ++i;
    });

    auto rest = new SoaTransform[(numJoints + 3) / 4];
    foreach (s, ref soa; rest) {
        foreach (lane; 0 .. 4) {
            immutable idx = s * 4 + lane;
            Transform t; // padding: zero translation, identity rotation, unit scale
            if (idx < numJoints) {
                t = transforms[idx];
                t.rotation = normalizeSafe4(t.rotation, Quat(0, 0, 0, 1));
            }
            soa.translation.x[lane] = t.translation.x;
            soa.translation.y[lane] = t.translation.y;
            soa.translation.z[lane] = t.translation.z;
            soa.rotation.x[lane] = t.rotation.x;
            soa.rotation.y[lane] = t.rotation.y;
            soa.rotation.z[lane] = t.rotation.z;
            soa.rotation.w[lane] = t.rotation.w;
            soa.scale.x[lane] = t.scale.x;
            soa.scale.y[lane] = t.scale.y;
            soa.scale.z[lane] = t.scale.z;
        }
    }
    skeleton = makeSkeleton(parents, rest, names);
    return true;
}

unittest {
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.testing : loadFixture, readRawCase;

    foreach (name; ["sk_single", "sk_five", "sk_multiroot", "sk_chain40", "sk_wide"]) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        Skeleton s;
        assert(buildSkeleton(c.skeleton, s), name);
        OutputArchive o;
        saveSkeleton(o, s);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
}

unittest {
    // Too many joints is rejected.
    RawSkeleton raw;
    raw.roots = new RawJoint[kMaxJoints + 1];
    Skeleton s;
    assert(!buildSkeleton(raw, s));
    raw.roots.length = 0;
    assert(buildSkeleton(raw, s) && s.numJoints == 0);
}
