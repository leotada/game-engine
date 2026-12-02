/// Test helpers for `engine.animation`. Compiled only into unittest builds.
module engine.animation.testing;

version (unittest):

import std.file : read;
import std.math : abs;

enum fixtureDir = "assets/animation/test/";

/// Loads a vendored `.ozz` fixture. Tests run from the repository root.
const(ubyte)[] loadFixture(string name) @trusted {
    return cast(const(ubyte)[]) read(fixtureDir ~ name);
}

/// Inputs of one offline-pipeline oracle case (`assets/animation/test/offline/synthetic/*.raw`,
/// format documented in `tools/ozz/golden/offline_gen.cc`).
struct RawCase {
    import engine.animation.offline.raw_animation : RawAnimation;
    import engine.animation.offline.raw_skeleton : RawSkeleton;

    RawSkeleton skeleton;
    RawAnimation animation;
    float[] params;
}

/// Parses a `.raw` oracle dump.
RawCase readRawCase(string name) @safe {
    import engine.animation.io.archive : InputArchive;
    import engine.animation.math.scalar : Quat, Transform, Vec3;
    import engine.animation.offline.raw_skeleton : RawJoint;

    // The dump has no endianness byte; prepend one so InputArchive reads it little-endian.
    auto ar = InputArchive(cast(const(ubyte)[]) [cast(ubyte) 1] ~ loadFixture(name));
    string str() {
        immutable n = ar.read!uint();
        return (cast(const(char)[]) ar.readBytes(n)).idup;
    }
    float f() { return ar.read!float(); }
    Vec3 v3() { immutable x = f(), y = f(), z = f(); return Vec3(x, y, z); }
    Quat q() { immutable x = f(), y = f(), z = f(), w = f(); return Quat(x, y, z, w); }
    RawJoint joint() {
        RawJoint j;
        j.name = str();
        j.transform.translation = v3();
        j.transform.rotation = q();
        j.transform.scale = v3();
        j.children = new RawJoint[ar.read!uint()];
        foreach (ref c; j.children) c = joint();
        return j;
    }

    RawCase c;
    while (ar.ok && !ar.empty) {
        immutable kind = ar.read!uint();
        switch (kind) {
            case 1:
                c.skeleton.roots = new RawJoint[ar.read!uint()];
                foreach (ref r; c.skeleton.roots) r = joint();
                break;
            case 2:
                import engine.animation.offline.raw_animation : RawJointTrack, RotationKey,
                    ScaleKey, TranslationKey;
                c.animation.duration = f();
                c.animation.name = str();
                c.animation.tracks = new RawJointTrack[ar.read!uint()];
                foreach (ref t; c.animation.tracks) {
                    t.translations = new TranslationKey[ar.read!uint()];
                    foreach (ref k; t.translations) { k.time = f(); k.value = v3(); }
                    t.rotations = new RotationKey[ar.read!uint()];
                    foreach (ref k; t.rotations) { k.time = f(); k.value = q(); }
                    t.scales = new ScaleKey[ar.read!uint()];
                    foreach (ref k; t.scales) { k.time = f(); k.value = v3(); }
                }
                break;
            case 100:
                c.params = new float[ar.read!uint()];
                foreach (ref p; c.params) p = f();
                break;
            default:
                assert(false, name ~ ": unknown section");
        }
    }
    assert(ar.ok, name ~ ": " ~ ar.error);
    return c;
}

/// Absolute/relative float comparison used by numeric tests.
bool near(float a, float b, float tol = 1e-5f) @safe pure nothrow @nogc {
    return abs(a - b) <= tol * (1.0f + abs(b));
}
