// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/raw_skeleton.cc + include/ozz/animation/offline/raw_skeleton.h @ 744eb9d
/// Offline skeleton: a joint tree with names and rest transforms, the input of `buildSkeleton`.
/// Import-time only (gameplay GC layer, see plan §15.4).
module engine.animation.offline.raw_skeleton;

import engine.animation.math.scalar : Transform;
import engine.animation.skeleton : kMaxJoints;

@safe:

struct RawJoint {
    string name;
    /// Rest pose, relative to the parent joint.
    Transform transform;
    RawJoint[] children;
}

struct RawSkeleton {
    RawJoint[] roots;

    /// Upstream only bounds the joint count.
    bool validate() const pure nothrow { return numJoints() <= kMaxJoints; }

    int numJoints() const pure nothrow {
        int n = 0;
        iterateJointsDF(this, (ref const RawJoint, int) { ++n; });
        return n;
    }
}

/// Visits every joint depth-first (parent before children, siblings in order), passing the
/// index of the parent in that same visiting order (`-1` for roots). This is the runtime joint
/// order produced by `buildSkeleton`.
void iterateJointsDF(ref const RawSkeleton skel, scope void delegate(ref const RawJoint, int parent) @safe pure nothrow fn) pure nothrow {
    int next = 0;
    void recurse(const(RawJoint)[] children, int parent) {
        foreach (ref j; children) {
            immutable self = next++;
            fn(j, parent);
            recurse(j.children, self);
        }
    }
    recurse(skel.roots, -1);
}

/// Visits every joint breadth-first per sibling list, like upstream `IterateJointsBF`: all
/// siblings, then each sibling's subtree in turn. `parent` is null for roots.
void iterateJointsBF(ref const RawSkeleton skel, scope void delegate(ref const RawJoint, const(RawJoint)* parent) @safe pure nothrow fn) pure nothrow @trusted {
    void recurse(const(RawJoint)[] children, const(RawJoint)* parent) {
        foreach (ref j; children) fn(j, parent);
        foreach (ref j; children) recurse(j.children, &j);
    }
    recurse(skel.roots, null);
}

unittest {
    RawSkeleton s;
    s.roots = [RawJoint("a", Transform.init, [RawJoint("a1"), RawJoint("a2", Transform.init, [RawJoint("a2x")])]),
               RawJoint("b")];
    assert(s.numJoints == 5 && s.validate());
    string order;
    int[] parents;
    iterateJointsDF(s, (ref const RawJoint j, int p) { order ~= j.name ~ " "; parents ~= p; });
    assert(order == "a a1 a2 a2x b ");
    assert(parents == [-1, 0, 0, 2, -1]);
    string bf;
    iterateJointsBF(s, (ref const RawJoint j, const(RawJoint)* p) { bf ~= j.name ~ " "; });
    assert(bf == "a b a1 a2 a2x ");
}
