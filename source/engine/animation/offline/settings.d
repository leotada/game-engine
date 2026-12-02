/// Import settings for the native glTF → `.ozz` pipeline (plan-ozz-animation-port.md §15.3).
/// Defaults match upstream's `reference.json`, so a default-constructed value reproduces
/// `gltf2ozz` with no config file.
module engine.animation.offline.settings;

import std.json;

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

/// The settings as the `"animation"` object of a glTF's `.meta` sidecar. Output file names are
/// not stored: the engine always uses `AnimImportSettings.forStem`.
JSONValue settingsToJson(const AnimImportSettings s) @trusted {
    JSONValue j = JSONValue(string[string].init);
    j["clip"] = s.clip;
    j["samplingRate"] = s.samplingRate;
    j["iframeInterval"] = s.iframeInterval;
    j["optimize"] = s.optimize;
    j["tolerance"] = s.tolerance;
    j["distance"] = s.distance;
    JSONValue[] ov;
    foreach (ref o; s.overrides) {
        JSONValue e = JSONValue(string[string].init);
        e["name"] = o.name;
        e["tolerance"] = o.tolerance;
        e["distance"] = o.distance;
        ov ~= e;
    }
    j["overrides"] = JSONValue(ov);
    j["additive"] = s.additive;
    j["additiveReference"] = s.additiveReference == AdditiveReference.skeleton ? "skeleton" : "animation";
    JSONValue m = JSONValue(string[string].init);
    m["enable"] = s.motion.enable;
    m["jointName"] = s.motion.jointName;
    m["position"] = componentToJson(s.motion.position);
    m["rotation"] = componentToJson(s.motion.rotation);
    j["motion"] = m;
    return j;
}

/// Reads settings written by `settingsToJson`; missing keys keep their defaults, and output names
/// follow `AnimImportSettings.forStem(stem)`. Throws on a malformed value.
AnimImportSettings settingsFromJson(const JSONValue j, string stem) @trusted {
    auto s = AnimImportSettings.forStem(stem);
    if (j.type != JSONType.object) return s;
    if (auto v = "clip" in j) s.clip = v.str;
    if (auto v = "samplingRate" in j) s.samplingRate = num(*v);
    if (auto v = "iframeInterval" in j) s.iframeInterval = num(*v);
    if (auto v = "optimize" in j) s.optimize = v.boolean;
    if (auto v = "tolerance" in j) s.tolerance = num(*v);
    if (auto v = "distance" in j) s.distance = num(*v);
    if (auto v = "overrides" in j) {
        foreach (ref e; v.array) {
            JointOptimizationOverride o;
            if (auto n = "name" in e) o.name = n.str;
            if (auto n = "tolerance" in e) o.tolerance = num(*n);
            if (auto n = "distance" in e) o.distance = num(*n);
            s.overrides ~= o;
        }
    }
    if (auto v = "additive" in j) s.additive = v.boolean;
    if (auto v = "additiveReference" in j) {
        if (v.str == "skeleton") s.additiveReference = AdditiveReference.skeleton;
        else if (v.str == "animation") s.additiveReference = AdditiveReference.animation;
        else throw new Exception("animation settings: unknown additiveReference '" ~ v.str ~ "'");
    }
    if (auto m = "motion" in j) {
        if (auto v = "enable" in *m) s.motion.enable = v.boolean;
        if (auto v = "jointName" in *m) s.motion.jointName = v.str;
        if (auto v = "position" in *m) componentFromJson(*v, s.motion.position);
        if (auto v = "rotation" in *m) componentFromJson(*v, s.motion.rotation);
    }
    return s;
}

private float num(const JSONValue v) @trusted {
    switch (v.type) {
        case JSONType.float_: return cast(float) v.floating;
        case JSONType.integer: return cast(float) v.integer;
        case JSONType.uinteger: return cast(float) v.uinteger;
        default: throw new Exception("animation settings: number expected");
    }
}

private immutable string[3] motionReferenceNames = ["absolute", "skeleton", "animation"];

private JSONValue componentToJson(const MotionComponentSettings c) @trusted {
    JSONValue j = JSONValue(string[string].init);
    j["components"] = c.components;
    j["reference"] = motionReferenceNames[c.reference];
    j["bake"] = c.bake;
    j["loop"] = c.loop;
    j["optimize"] = c.optimize;
    j["tolerance"] = c.tolerance;
    return j;
}

private void componentFromJson(const JSONValue j, ref MotionComponentSettings c) @trusted {
    if (auto v = "components" in j) c.components = v.str;
    if (auto v = "reference" in j) {
        bool found;
        foreach (i, n; motionReferenceNames) {
            if (n == v.str) {
                c.reference = cast(MotionReference) i;
                found = true;
            }
        }
        if (!found) throw new Exception("animation settings: unknown motion reference '" ~ v.str ~ "'");
    }
    if (auto v = "bake" in j) c.bake = v.boolean;
    if (auto v = "loop" in j) c.loop = v.boolean;
    if (auto v = "optimize" in j) c.optimize = v.boolean;
    if (auto v = "tolerance" in j) c.tolerance = num(*v);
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
    auto back = settingsFromJson(parseJSON(settingsToJson(s).toString()), "hero");
    assert(back == s);
    // Missing keys keep the defaults; partial objects are fine.
    assert(settingsFromJson(parseJSON(`{"optimize":false}`), "x").optimize == false);
    assert(settingsFromJson(parseJSON(`{}`), "x") == AnimImportSettings.forStem("x"));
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
