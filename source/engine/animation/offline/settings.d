/// Import settings for the native glTF → `.ozz` pipeline (plan-ozz-animation-port.md §15.3).
/// Defaults match upstream's `reference.json`, so a default-constructed value reproduces
/// `gltf2ozz` with no config file.
module engine.animation.offline.settings;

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
