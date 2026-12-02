/// `dawnforge-animc`: native glTF → `.ozz` animation importer (no C++ `gltf2ozz` needed).
///
///   dawnforge-animc --file=<model.gltf|glb> [--out=<dir>] [--clip=<wildcard>]
///                   [--sampling-rate=<hz>] [--iframe-interval=<s>] [--no-optimize]
///                   [--tolerance=<m>] [--distance=<m>] [--additive[=skeleton]]
///                   [--motion[=<joint>]] [--motion-position=<xyz>] [--motion-rotation=<xyz>]
///                   [--motion-reference=absolute|skeleton|animation] [--motion-no-bake] [--motion-loop]
///                   [--upstream-names]
///
/// `--motion` extracts root motion (joint 0, or the first joint matching `<joint>`) into
/// `<stem>_<clip>_motion_track.ozz` (position then rotation track); defaults: position `xz`,
/// rotation `y` (yaw), skeleton reference, baked out of the clip, no loop.
///
/// `--additive` writes delta clips for additive blending, against each track's first key, or
/// against the skeleton rest pose with `--additive=skeleton`.
///
/// Outputs go next to the glTF unless `--out` is given, named `<stem>_skeleton.ozz` and
/// `<stem>_<clip>.ozz` (the engine layout), or `skeleton.ozz` / `<clip>.ozz` with
/// `--upstream-names` (byte-identical to upstream `gltf2ozz` with the same settings).
module animc_main;

import engine.animation.offline.gltf_import : importGltfAnimations;
import engine.animation.offline.settings : AdditiveReference, AnimImportSettings, MotionReference;
import std.conv : to;
import std.path : baseName, dirName, stripExtension;
import std.stdio : stderr, writeln;
import std.string : startsWith;

enum usage = "usage: dawnforge-animc --file=<model.gltf|glb> [--out=<dir>] [--clip=<wildcard>]\n"
    ~ "       [--sampling-rate=<hz>] [--iframe-interval=<s>] [--no-optimize]\n"
    ~ "       [--tolerance=<m>] [--distance=<m>] [--additive[=skeleton]]\n"
    ~ "       [--motion[=<joint>]] [--motion-position=<xyz>] [--motion-rotation=<xyz>]\n"
    ~ "       [--motion-reference=absolute|skeleton|animation] [--motion-no-bake] [--motion-loop]\n"
    ~ "       [--upstream-names]";

int main(string[] args) {
    string file, outDir;
    bool upstreamNames;
    AnimImportSettings s;
    AnimImportSettings custom; // option values, applied after the naming is chosen
    try {
        foreach (a; args[1 .. $]) {
            string value(string key) { return a[key.length .. $]; }
            if (a.startsWith("--file=")) file = value("--file=");
            else if (a.startsWith("--out=")) outDir = value("--out=");
            else if (a.startsWith("--clip=")) custom.clip = value("--clip=");
            else if (a.startsWith("--sampling-rate=")) custom.samplingRate = value("--sampling-rate=").to!float;
            else if (a.startsWith("--iframe-interval=")) custom.iframeInterval = value("--iframe-interval=").to!float;
            else if (a == "--no-optimize") custom.optimize = false;
            else if (a.startsWith("--tolerance=")) custom.tolerance = value("--tolerance=").to!float;
            else if (a.startsWith("--distance=")) custom.distance = value("--distance=").to!float;
            else if (a == "--additive" || a == "--additive=animation") custom.additive = true;
            else if (a == "--additive=skeleton") {
                custom.additive = true;
                custom.additiveReference = AdditiveReference.skeleton;
            }
            else if (a == "--motion") custom.motion.enable = true;
            else if (a.startsWith("--motion=")) {
                custom.motion.enable = true;
                custom.motion.jointName = value("--motion=");
            }
            else if (a.startsWith("--motion-position=")) custom.motion.position.components = value("--motion-position=");
            else if (a.startsWith("--motion-rotation=")) custom.motion.rotation.components = value("--motion-rotation=");
            else if (a.startsWith("--motion-reference=")) {
                immutable r = value("--motion-reference=").to!MotionReference;
                custom.motion.position.reference = r;
                custom.motion.rotation.reference = r;
            }
            else if (a == "--motion-no-bake") custom.motion.position.bake = custom.motion.rotation.bake = false;
            else if (a == "--motion-loop") custom.motion.position.loop = custom.motion.rotation.loop = true;
            else if (a == "--upstream-names") upstreamNames = true;
            else if (a == "--help" || a == "-h") { writeln(usage); return 0; }
            else { stderr.writeln("unknown option: ", a, "\n", usage); return 2; }
        }
    } catch (Exception e) {
        stderr.writeln("bad option value: ", e.msg);
        return 2;
    }
    if (file.length == 0) {
        stderr.writeln(usage);
        return 2;
    }
    if (outDir.length == 0) outDir = dirName(file);

    s = upstreamNames ? AnimImportSettings.init : AnimImportSettings.forStem(baseName(stripExtension(file)));
    s.clip = custom.clip;
    s.samplingRate = custom.samplingRate;
    s.iframeInterval = custom.iframeInterval;
    s.optimize = custom.optimize;
    s.tolerance = custom.tolerance;
    s.distance = custom.distance;
    s.additive = custom.additive;
    s.additiveReference = custom.additiveReference;
    immutable motionFile = s.motion.filename;
    s.motion = custom.motion;
    s.motion.filename = motionFile;

    string message;
    string[] written;
    if (!importGltfAnimations(file, s, outDir, message, written)) {
        stderr.writeln("dawnforge-animc: ", message);
        return 1;
    }
    foreach (w; written) writeln(w);
    return 0;
}
