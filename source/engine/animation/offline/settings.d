/// Import settings for the native glTF → `.ozz` pipeline (plan-ozz-animation-port.md §15.3).
/// Defaults match upstream's `reference.json`, so a default-constructed value reproduces
/// `gltf2ozz` with no config file.
module engine.animation.offline.settings;

import engine.scene.kdl;
import engine.scene.kdl_utils;

@safe:

/// Per-joint optimizer override; `name` accepts `*` and `?` wildcards. When several patterns
/// match a joint, the first one wins (upstream inserts and never overwrites).
struct JointOptimizationOverride {
    string name = "*";
    float tolerance = 1e-3f;
    float distance = 1e-1f;
}

/// Reference pose an additive clip is computed against.
enum AdditiveReference {
    animation, /// first keyframe of each track
    skeleton,  /// skeleton rest pose
}

/// Root-motion reference pose.
enum MotionReference {
    absolute,
    skeleton,
    animation,
}

/// Settings of one root-motion component (position or rotation).
struct MotionComponentSettings {
    string components;            /// subset of "xyz" (position) or of "xyz" as yaw/pitch/roll axes (rotation)
    MotionReference reference = MotionReference.skeleton;
    bool bake = true;             /// remove the extracted motion from the animation
    bool loop = false;            /// distribute the begin/end difference so the clip loops
    bool optimize = true;
    float tolerance = 1e-3f;      /// track optimizer tolerance (m for position, rad for rotation)
}

/// Root-motion extraction (upstream `tracks.motion`).
struct MotionSettings {
    bool enable = false;
    string filename = "*_motion_track.ozz"; /// `*` is replaced by the clip name
    string jointName;                        /// empty: joint 0
    MotionComponentSettings position = MotionComponentSettings("xz");
    MotionComponentSettings rotation = MotionComponentSettings("y");
}

struct AnimImportSettings {
    /// Skeleton output file name.
    string skeletonFilename = "skeleton.ozz";
    /// Clip filter; `*` and `?` wildcards.
    string clip = "*";
    /// Animation output file name; `*` is replaced by the clip name.
    string animationFilename = "*.ozz";
    /// Sampling rate (Hz) for CUBICSPLINE channels; `<= 0` means 30 Hz.
    float samplingRate = 0;
    /// Seconds between iframes, 0 for none.
    float iframeInterval = 10;
    /// Keyframe reduction.
    bool optimize = true;
    float tolerance = 1e-3f;
    float distance = 1e-1f;
    JointOptimizationOverride[] overrides;
    /// Delta animation for additive blending.
    bool additive = false;
    AdditiveReference additiveReference = AdditiveReference.animation;
    MotionSettings motion;

    /// Settings whose outputs are prefixed by `stem`, the engine's layout next to the source
    /// file: `<stem>_skeleton.ozz`, `<stem>_<clip>.ozz`, `<stem>_<clip>_motion_track.ozz`.
    static AnimImportSettings forStem(string stem) pure nothrow {
        AnimImportSettings s;
        s.skeletonFilename = stem ~ "_skeleton.ozz";
        s.animationFilename = stem ~ "_*.ozz";
        s.motion.filename = stem ~ "_*_motion_track.ozz";
        return s;
    }
}

/// The settings as the `animation` node of a glTF's `.meta` sidecar. Output file names are
/// not stored: the engine always uses `AnimImportSettings.forStem`.
KdlNode settingsToKdlNode(const AnimImportSettings s) @trusted {
    KdlNode j = makeKdlNode("animation");
    addProp(j, "clip", s.clip);
    addProp(j, "samplingRate", cast(double) s.samplingRate);
    addProp(j, "iframeInterval", cast(double) s.iframeInterval);
    addProp(j, "optimize", s.optimize);
    addProp(j, "tolerance", cast(double) s.tolerance);
    addProp(j, "distance", cast(double) s.distance);
    if (s.overrides.length > 0) {
        KdlNode ov = makeKdlNode("overrides");
        foreach (ref o; s.overrides) {
            KdlNode e = makeKdlNode("override");
            addProp(e, "name", o.name);
            addProp(e, "tolerance", cast(double) o.tolerance);
            addProp(e, "distance", cast(double) o.distance);
            ov.children ~= e;
        }
        j.children ~= ov;
    }
    addProp(j, "additive", s.additive);
    addProp(j, "additiveReference", s.additiveReference == AdditiveReference.skeleton ? "skeleton" : "animation");
    KdlNode m = makeKdlNode("motion");
    addProp(m, "enable", s.motion.enable);
    addProp(m, "jointName", s.motion.jointName);
    m.children ~= componentToKdlNode("position", s.motion.position);
    m.children ~= componentToKdlNode("rotation", s.motion.rotation);
    j.children ~= m;
    return j;
}

/// Reads settings written by `settingsToKdlNode`; missing keys keep their defaults, and output names
/// follow `AnimImportSettings.forStem(stem)`. Throws on a malformed value.
AnimImportSettings settingsFromKdlNode(const KdlNode j, string stem) @trusted {
    auto s = AnimImportSettings.forStem(stem);
    string sv;
    bool bv;
    if (tryPropStr(j, "clip", sv)) s.clip = sv;
    if (auto p = findProp(j, "samplingRate")) s.samplingRate = num(p.value);
    if (auto p = findProp(j, "iframeInterval")) s.iframeInterval = num(p.value);
    if (tryPropBool(j, "optimize", bv)) s.optimize = bv;
    if (auto p = findProp(j, "tolerance")) s.tolerance = num(p.value);
    if (auto p = findProp(j, "distance")) s.distance = num(p.value);
    if (auto ov = findChild(j, "overrides")) {
        foreach (ref const e; ov.children) {
            JointOptimizationOverride o;
            if (tryPropStr(e, "name", sv)) o.name = sv;
            if (auto p = findProp(e, "tolerance")) o.tolerance = num(p.value);
            if (auto p = findProp(e, "distance")) o.distance = num(p.value);
            s.overrides ~= o;
        }
    }
    if (tryPropBool(j, "additive", bv)) s.additive = bv;
    if (tryPropStr(j, "additiveReference", sv)) {
        if (sv == "skeleton") s.additiveReference = AdditiveReference.skeleton;
        else if (sv == "animation") s.additiveReference = AdditiveReference.animation;
        else throw new Exception("animation settings: unknown additiveReference '" ~ sv ~ "'");
    }
    if (auto m = findChild(j, "motion")) {
        if (tryPropBool(*m, "enable", bv)) s.motion.enable = bv;
        if (tryPropStr(*m, "jointName", sv)) s.motion.jointName = sv;
        if (auto pos = findChild(*m, "position")) componentFromKdlNode(*pos, s.motion.position);
        if (auto rot = findChild(*m, "rotation")) componentFromKdlNode(*rot, s.motion.rotation);
    }
    return s;
}

private float num(ref const KdlValue v) @trusted {
    if (v.isNumber()) return v.asFloat();
    throw new Exception("animation settings: number expected");
}

private immutable string[3] motionReferenceNames = ["absolute", "skeleton", "animation"];

private KdlNode componentToKdlNode(string name, const MotionComponentSettings c) @trusted {
    KdlNode j = makeKdlNode(name);
    addProp(j, "components", c.components);
    addProp(j, "reference", motionReferenceNames[c.reference]);
    addProp(j, "bake", c.bake);
    addProp(j, "loop", c.loop);
    addProp(j, "optimize", c.optimize);
    addProp(j, "tolerance", cast(double) c.tolerance);
    return j;
}

private void componentFromKdlNode(const ref KdlNode j, ref MotionComponentSettings c) @trusted {
    string sv;
    bool bv;
    if (tryPropStr(j, "components", sv)) c.components = sv;
    if (tryPropStr(j, "reference", sv)) {
        bool found;
        foreach (i, n; motionReferenceNames) {
            if (n == sv) {
                c.reference = cast(MotionReference) i;
                found = true;
            }
        }
        if (!found) throw new Exception("animation settings: unknown motion reference '" ~ sv ~ "'");
    }
    if (tryPropBool(j, "bake", bv)) c.bake = bv;
    if (tryPropBool(j, "loop", bv)) c.loop = bv;
    if (tryPropBool(j, "optimize", bv)) c.optimize = bv;
    if (auto p = findProp(j, "tolerance")) c.tolerance = num(p.value);
}

unittest {
    auto s = AnimImportSettings.forStem("hero");
    s.clip = "Walk*";
    s.iframeInterval = 0;
    s.overrides = [JointOptimizationOverride("Hand*", 0.01f, 0.05f)];
    s.additive = true;
    s.additiveReference = AdditiveReference.skeleton;
    s.motion.enable = true;
    s.motion.rotation.reference = MotionReference.animation;
    auto back = settingsFromKdlNode(parseKdlNode(formatKdlNode(settingsToKdlNode(s))), "hero");
    assert(back == s);
    assert(settingsFromKdlNode(parseKdlNode(`animation optimize=false`), "x").optimize == false);
    assert(settingsFromKdlNode(parseKdlNode(`animation`), "x") == AnimImportSettings.forStem("x"));
}

/// Upstream `strmatch`: `?` matches one character, `*` any run (possibly empty).
bool wildcardMatch(const(char)[] str, const(char)[] pattern) pure nothrow @nogc {
    while (pattern.length) {
        if (pattern[0] == '?') {
            if (!str.length) return false;
        } else if (pattern[0] == '*') {
            if (wildcardMatch(str, pattern[1 .. $])) return true;
            if (str.length && wildcardMatch(str[1 .. $], pattern)) return true;
            return false;
        } else {
            if (!str.length || str[0] != pattern[0]) return false;
        }
        str = str[1 .. $];
        pattern = pattern[1 .. $];
    }
    return str.length == 0;
}

/// Upstream `OzzImporter::BuildFilename`: replaces every `*` of `pattern` by `name`, after
/// turning the characters invalid in a path into `_`.
string buildFilename(string pattern, const(char)[] name) pure nothrow {
    import std.array : replace;
    char[] fixed = name.dup;
    foreach (ref c; fixed) {
        switch (c) {
            case '<', '>', ':', '/', '\\', '|', '?', '*': c = '_'; break;
            default: break;
        }
    }
    return pattern.replace("*", fixed.idup);
}

unittest {
    assert(wildcardMatch("Hips", "*"));
    assert(wildcardMatch("", "*"));
    assert(wildcardMatch("LeftArm", "Left*"));
    assert(wildcardMatch("Arm1", "Arm?"));
    assert(!wildcardMatch("Arm", "Arm?"));
    assert(!wildcardMatch("Leg", "Arm*"));
    assert(wildcardMatch("a_b_c", "*_*_?"));
    assert(buildFilename("*.ozz", "run/fast") == "run_fast.ozz");
    assert(buildFilename("x_*_motion_track.ozz", "Walk") == "x_Walk_motion_track.ozz");
    auto s = AnimImportSettings.forStem("hero");
    assert(s.skeletonFilename == "hero_skeleton.ozz");
    assert(buildFilename(s.animationFilename, "Walk") == "hero_Walk.ozz");
}
