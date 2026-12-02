// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/gltf/gltf2ozz.cc and src/animation/offline/tools/import2ozz_{skel,anim}.cc
// @ 744eb9d
/// Native glTF 2.0 → `.ozz` importer: the skeleton and every matching animation clip of a
/// `.gltf`/`.glb`, built and written exactly as upstream's `gltf2ozz` does (byte-identical
/// output for the same settings). Import-time only, GC allowed.
module engine.animation.offline.gltf_import;

import engine.animation.clip : Animation, saveAnimation;
import engine.animation.gltf_common;
import engine.animation.io.archive_writer : OutputArchive;
import engine.animation.math.scalar : Quat, Transform, Vec3;
import engine.animation.offline.additive_builder : buildAdditive, restPoseTransforms;
import engine.animation.offline.animation_builder : buildAnimation;
import engine.animation.offline.animation_optimizer;
import engine.animation.offline.fmath : sqrtf, toAffine;
import engine.animation.offline.motion_extractor : MotionExtractor;
import engine.animation.offline.raw_animation;
import engine.animation.offline.raw_animation_utils : FixedRateSamplingTime;
import engine.animation.offline.raw_skeleton;
import engine.animation.offline.raw_track;
import engine.animation.offline.settings;
import engine.animation.offline.skeleton_builder : buildSkeleton;
import engine.animation.skeleton;
import engine.animation.track : Float3Track, QuaternionTrack, Track, saveTrack;
import std.json;

@safe:

/// One output archive of an import.
struct ImportedFile {
    string name; /// file name, relative to the output directory
    const(ubyte)[] data;
}

/// Imports `path` and returns the archives it produces, without touching the disk.
/// On failure returns false with a message.
bool importGltf(string path, const AnimImportSettings settings, out ImportedFile[] files,
                out string message) @trusted {
    import std.file : read;
    import std.path : dirName;
    try {
        GltfDoc doc;
        doc.load(cast(const(ubyte)[]) read(path), dirName(path));
        return doc.run(settings, files, message);
    } catch (Exception e) {
        message = e.msg.idup;
        return false;
    }
}

/// Imports `path` and writes its archives to `outDir`; `written` lists the files' full paths.
bool importGltfAnimations(string path, const AnimImportSettings settings, string outDir,
                          out string message, out string[] written) @trusted {
    import std.file : mkdirRecurse, write;
    import std.path : buildPath;
    ImportedFile[] files;
    if (!importGltf(path, settings, files, message)) return false;
    try {
        mkdirRecurse(outDir);
        foreach (ref f; files) {
            immutable p = buildPath(outDir, f.name);
            write(p, f.data);
            written ~= p;
        }
    } catch (Exception e) {
        message = e.msg.idup;
        return false;
    }
    return true;
}

/// True if the `.gltf`/`.glb` at `path` declares at least one animation, i.e. has content for
/// `importGltfAnimations`. False on any read or parse error.
bool gltfHasAnimations(string path) @trusted nothrow {
    import std.file : read;
    try {
        auto bytes = cast(const(ubyte)[]) read(path);
        string json;
        if (bytes.length >= 12 && readU32le(bytes, 0) == GLB_MAGIC) {
            if (bytes.length < 20 || readU32le(bytes, 16) != GLB_CHUNK_JSON) return false;
            immutable len = readU32le(bytes, 12);
            if (20 + cast(size_t) len > bytes.length) return false;
            json = cast(string) bytes[20 .. 20 + len].idup;
        } else {
            json = cast(string) bytes.idup;
        }
        auto root = parseJSON(json);
        if (root.type != JSONType.object) return false;
        if (auto a = "animations" in root.object) return a.type == JSONType.array && a.array.length > 0;
        return false;
    } catch (Exception) {
        return false;
    }
}

unittest {
    assert(gltfHasAnimations(fixtureDir ~ "gltf/cesium_man.gltf"));
    assert(!gltfHasAnimations("does/not/exist.gltf"));
}

private:

struct GNode {
    string name;
    int[] children;
    float[] matrix, translation, rotation, scale;
}

struct GSkin {
    int skeleton = -1;
    int[] joints;
}

struct GChannel {
    int sampler;
    int targetNode = -1;
    string path;
}

struct GSampler {
    int input, output;
    string interpolation = "LINEAR";
}

struct GAnimation {
    string name;
    GChannel[] channels;
    GSampler[] samplers;
}

/// Float view of a float accessor, as upstream's `BufferView<T>` (float components only).
struct FloatView {
    const(ubyte)[] buf;
    size_t offset, stride, count;
    uint comps;

    float at(size_t i, uint c) const @trusted {
        return readF32le(buf, offset + i * stride + c * 4);
    }

    Vec3 vec3(size_t i) const { return Vec3(at(i, 0), at(i, 1), at(i, 2)); }
    Quat quat(size_t i) const { return Quat(at(i, 0), at(i, 1), at(i, 2), at(i, 3)); }
}

uint typeComps(string type) pure nothrow @nogc {
    switch (type) {
        case "SCALAR": return 1;
        case "VEC2": return 2;
        case "VEC3": return 3;
        case "VEC4": return 4;
        case "MAT4": return 16;
        default: return 0;
    }
}

float[] floatArray(ref JSONValue obj, string key) @trusted {
    if (key !in obj.object) return null;
    float[] r;
    foreach (ref v; obj[key].array) r ~= jsonFloat(v);
    return r;
}

int[] intArray(ref JSONValue obj, string key) @trusted {
    if (key !in obj.object) return null;
    int[] r;
    foreach (ref v; obj[key].array) r ~= cast(int) v.integer;
    return r;
}

int intOr(ref JSONValue obj, string key, int def) @trusted {
    if (key !in obj.object) return def;
    return cast(int) obj[key].integer;
}

string strOr(ref JSONValue obj, string key, string def) @trusted {
    if (key !in obj.object) return def;
    return obj[key].str;
}

/// Upstream `FixupNames`: empty names become `<prefix><index>`, duplicates get `_<index>`
/// appended until unique.
void fixupNames(T)(T[] data, string prefix) {
    import std.conv : to;
    bool[string] names;
    foreach (i, ref d; data) {
        string name = d.name;
        if (name.length == 0) name = prefix ~ i.to!string;
        while (name in names) name ~= "_" ~ i.to!string;
        names[name] = true;
        d.name = name;
    }
}

struct GltfDoc {
    JSONValue root;
    const(ubyte)[][] buffers;
    GNode[] nodes;
    GSkin[] skins;
    int[][] sceneNodes;
    int defaultScene = -1;
    GAnimation[] animations;

    void load(const(ubyte)[] bytes, string baseDir) @trusted {
        parseGltfContainer(bytes, baseDir, root, buffers);
        if ("nodes" in root.object) {
            foreach (ref n; root["nodes"].array) {
                GNode g;
                g.name = strOr(n, "name", "");
                g.children = intArray(n, "children");
                g.matrix = floatArray(n, "matrix");
                g.translation = floatArray(n, "translation");
                g.rotation = floatArray(n, "rotation");
                g.scale = floatArray(n, "scale");
                foreach (c; g.children) {
                    if (c < 0 || c >= root["nodes"].array.length) throw new Exception("glTF: node child index out of range");
                }
                if (g.matrix.length && g.matrix.length != 16) throw new Exception("glTF: node matrix must have 16 values");
                if (g.translation.length && g.translation.length != 3) throw new Exception("glTF: node translation must have 3 values");
                if (g.rotation.length && g.rotation.length != 4) throw new Exception("glTF: node rotation must have 4 values");
                if (g.scale.length && g.scale.length != 3) throw new Exception("glTF: node scale must have 3 values");
                nodes ~= g;
            }
        }
        if ("skins" in root.object) {
            foreach (ref s; root["skins"].array) {
                GSkin g;
                g.skeleton = intOr(s, "skeleton", -1);
                g.joints = intArray(s, "joints");
                foreach (j; g.joints ~ (g.skeleton >= 0 ? [g.skeleton] : null)) {
                    if (j < 0 || j >= nodes.length) throw new Exception("glTF: skin joint index out of range");
                }
                skins ~= g;
            }
        }
        if ("scenes" in root.object) {
            foreach (ref s; root["scenes"].array) {
                auto ns = intArray(s, "nodes");
                foreach (n; ns) {
                    if (n < 0 || n >= nodes.length) throw new Exception("glTF: scene node index out of range");
                }
                sceneNodes ~= ns;
            }
        }
        defaultScene = intOr(root, "scene", -1);
        if ("animations" in root.object) {
            foreach (ref a; root["animations"].array) {
                GAnimation g;
                g.name = strOr(a, "name", "");
                if ("samplers" in a.object) {
                    foreach (ref s; a["samplers"].array) {
                        GSampler gs;
                        gs.input = intOr(s, "input", -1);
                        gs.output = intOr(s, "output", -1);
                        gs.interpolation = strOr(s, "interpolation", "LINEAR");
                        g.samplers ~= gs;
                    }
                }
                if ("channels" in a.object) {
                    foreach (ref c; a["channels"].array) {
                        GChannel gc;
                        gc.sampler = intOr(c, "sampler", -1);
                        if (gc.sampler < 0 || gc.sampler >= g.samplers.length) throw new Exception("glTF: channel sampler index out of range");
                        if ("target" in c.object) {
                            gc.targetNode = intOr(c["target"], "node", -1);
                            gc.path = strOr(c["target"], "path", "");
                        }
                        if (gc.targetNode >= cast(int) nodes.length) throw new Exception("glTF: channel target node out of range");
                        g.channels ~= gc;
                    }
                }
                animations ~= g;
            }
        }
        fixupNames(nodes, "node_");
        fixupNames(animations, "animation_");
    }

    bool run(const AnimImportSettings settings, ref ImportedFile[] files, ref string message) @trusted {
        RawSkeleton raw;
        if (!importSkeleton(raw, message)) return false;
        if (!uniqueJointNames(raw, message)) return false;
        Skeleton skeleton;
        if (!buildSkeleton(raw, skeleton)) {
            message = "Failed to build runtime skeleton.";
            return false;
        }
        OutputArchive sa;
        saveSkeleton(sa, skeleton);
        files ~= ImportedFile(settings.skeletonFilename, sa.data);

        foreach (ref a; animations) {
            if (!wildcardMatch(a.name, settings.clip)) continue;
            RawAnimation anim;
            if (!importAnimation(a, skeleton, settings.samplingRate, anim, message)) return false;
            anim.name = a.name;
            if (settings.motion.enable) {
                RawAnimation baked;
                if (!extractMotion(anim, skeleton, settings.motion, files, baked, message)) return false;
                anim = baked;
            }
            if (!exportAnimation(anim, skeleton, settings, files, message)) return false;
        }
        return true;
    }

    // --- Skeleton ------------------------------------------------------------------------------

    bool importSkeleton(out RawSkeleton skeleton, ref string message) {
        if (sceneNodes.length == 0) {
            message = "No scenes found.";
            return false;
        }
        int scene = defaultScene == -1 ? 0 : defaultScene;
        if (scene < 0 || scene >= sceneNodes.length) {
            message = "glTF: default scene index out of range";
            return false;
        }
        if (sceneNodes[scene].length == 0) {
            message = "Scene has no node.";
            return false;
        }

        int[] roots;
        auto sceneSkins = skinsForScene(sceneNodes[scene]);
        if (sceneSkins.length == 0) {
            roots = sceneNodes[scene].dup;
        } else {
            findSkinRootJointIndices(sceneSkins, roots);
        }
        import std.algorithm.iteration : uniq;
        import std.algorithm.sorting : sort;
        import std.array : array;
        sort(roots);
        roots = roots.uniq.array;

        skeleton.roots = new RawJoint[roots.length];
        foreach (i, r; roots) {
            if (!importNode(r, skeleton.roots[i], message, 0)) return false;
        }
        if (!skeleton.validate()) {
            message = "Output skeleton failed validation.";
            return false;
        }
        return true;
    }

    GSkin[] skinsForScene(const(int)[] scene) {
        bool[int] found;
        int[] open = scene.dup;
        while (open.length) {
            immutable n = open[$ - 1];
            open = open[0 .. $ - 1];
            if (n in found) continue;
            found[n] = true;
            open ~= nodes[n].children;
        }
        GSkin[] result;
        foreach (ref s; skins) {
            if (s.joints.length && (s.joints[0] in found)) result ~= s;
        }
        return result;
    }

    void findSkinRootJointIndices(const(GSkin)[] sceneSkins, ref int[] roots) {
        enum int noParent = -1, visited = -2;
        auto parents = new int[nodes.length];
        parents[] = noParent;
        foreach (n, ref node; nodes) {
            foreach (c; node.children) parents[c] = cast(int) n;
        }
        foreach (ref skin; sceneSkins) {
            if (skin.joints.length == 0) continue;
            if (skin.skeleton != -1) {
                parents[skin.skeleton] = visited;
                roots ~= skin.skeleton;
                continue;
            }
            int root = skin.joints[0];
            while (root != visited && parents[root] != noParent) root = parents[root];
            if (root != visited) roots ~= root;
        }
    }

    bool importNode(int index, ref RawJoint joint, ref string message, int depth) {
        if (depth > 1024) {
            message = "glTF: node hierarchy is cyclic or too deep";
            return false;
        }
        auto node = &nodes[index];
        joint.name = node.name;
        if (!nodeTransform(*node, joint.transform)) {
            message = "Failed to extract transformation from node \"" ~ node.name ~ "\".";
            return false;
        }
        joint.children = new RawJoint[node.children.length];
        foreach (i, c; node.children) {
            if (!importNode(c, joint.children[i], message, depth + 1)) return false;
        }
        return true;
    }

    static bool nodeTransform(ref const GNode node, out Transform t) {
        t = Transform.init;
        if (node.matrix.length) {
            float[16] m = node.matrix[0 .. 16];
            return toAffine(m, t.translation, t.rotation, t.scale);
        }
        if (node.translation.length) t.translation = Vec3(node.translation[0], node.translation[1], node.translation[2]);
        if (node.rotation.length) t.rotation = Quat(node.rotation[0], node.rotation[1], node.rotation[2], node.rotation[3]);
        if (node.scale.length) t.scale = Vec3(node.scale[0], node.scale[1], node.scale[2]);
        return true;
    }

    static bool uniqueJointNames(ref const RawSkeleton raw, ref string message) {
        bool[string] names;
        bool ok = true;
        iterateJointsDF(raw, (ref const RawJoint j, int) {
            if (!ok) return;
            if (j.name in names) {
                message = "Skeleton contains at least one non-unique joint name \"" ~ j.name ~ "\", which is not supported.";
                ok = false;
            }
            names[j.name] = true;
        });
        return ok;
    }

    // --- Animation -----------------------------------------------------------------------------

    const(GNode)* findNodeByName(const(char)[] name) const {
        foreach (ref n; nodes) {
            if (n.name == name) return &n;
        }
        return null;
    }

    bool importAnimation(ref const GAnimation a, ref const Skeleton skeleton, float samplingRate,
                         out RawAnimation animation, ref string message) {
        if (samplingRate <= 0.0f) samplingRate = 30.0f;
        animation.name = a.name;
        animation.duration = 0.0f;
        immutable numJoints = skeleton.numJoints;
        animation.tracks = new RawJointTrack[numJoints];

        size_t[][string] channelsPerJoint;
        foreach (ci, ref c; a.channels) {
            if (c.targetNode == -1) continue;
            if (c.path != "translation" && c.path != "rotation" && c.path != "scale") continue;
            channelsPerJoint[nodes[c.targetNode].name] ~= ci;
        }

        foreach (i; 0 .. numJoints) {
            immutable string jointName = skeleton.jointName(i).idup;
            auto track = &animation.tracks[i];
            if (auto chans = jointName in channelsPerJoint) {
                foreach (ci; *chans) {
                    const c = &a.channels[ci];
                    if (!sampleAnimationChannel(a.samplers[c.sampler], c.path, samplingRate,
                                                animation.duration, *track, message)) return false;
                }
            }
            auto node = findNodeByName(jointName);
            assert(node !is null);
            // Pads the rest pose of components without a channel in this animation.
            if (track.translations.length == 0) {
                Vec3 v = node.translation.length
                    ? Vec3(node.translation[0], node.translation[1], node.translation[2]) : Vec3(0, 0, 0);
                track.translations = [TranslationKey(0.0f, v)];
            }
            if (track.rotations.length == 0) {
                Quat q = node.rotation.length
                    ? Quat(node.rotation[0], node.rotation[1], node.rotation[2], node.rotation[3]) : Quat(0, 0, 0, 1);
                track.rotations = [RotationKey(0.0f, q)];
            }
            if (track.scales.length == 0) {
                Vec3 v = node.scale.length ? Vec3(node.scale[0], node.scale[1], node.scale[2]) : Vec3(1, 1, 1);
                track.scales = [ScaleKey(0.0f, v)];
            }
        }

        if (!animation.validate()) {
            message = "Animation '" ~ animation.name ~ "' failed validation.";
            return false;
        }
        return true;
    }

    /// Accessor as a float view, or an empty one when its elements are not `comps` floats
    /// (upstream's `BufferView<T>` element size check).
    FloatView floatView(int accessor, uint comps) @trusted {
        auto acc = accessorJson(accessor);
        FloatView v;
        if (cast(uint) acc["componentType"].integer != CT_FLOAT) return v;
        if (typeComps(acc["type"].str) != comps) return v;
        static immutable uint[1] allowed = [CT_FLOAT];
        auto s = resolveAccessor(root, buffers, accessor, comps, allowed[]);
        v.buf = s.buf;
        v.offset = s.offset;
        v.stride = s.stride;
        v.count = s.count;
        v.comps = comps;
        return v;
    }

    JSONValue accessorJson(int accessor) @trusted {
        if ("accessors" !in root.object || accessor < 0 || accessor >= root["accessors"].array.length)
            throw new Exception("glTF: accessor index out of range");
        return root["accessors"].array[accessor];
    }

    size_t accessorCount(int accessor) @trusted {
        return cast(size_t) accessorJson(accessor)["count"].integer;
    }

    bool sampleAnimationChannel(ref const GSampler sampler, string targetPath, float samplingRate,
                                ref float duration, ref RawJointTrack track, ref string message) @trusted {
        if (sampler.interpolation.length == 0) {
            message = "Invalid sampler interpolation.";
            return false;
        }
        auto input = accessorJson(sampler.input);
        if ("max" !in input.object || input["max"].array.length != 1) {
            message = "glTF: animation sampler input accessor must have a 1-component max";
            return false;
        }
        // The max of the input accessor is the channel duration (required by the spec).
        immutable float channelDuration = jsonFloat(input["max"].array[0]);
        if (channelDuration > duration) duration = channelDuration;

        auto timestamps = floatView(sampler.input, 1);
        if (timestamps.count == 0) return true;

        bool valid = false;
        if (targetPath == "translation") {
            valid = sampleChannel!TranslationKey(sampler, timestamps, samplingRate, track.translations, message);
        } else if (targetPath == "rotation") {
            valid = sampleChannel!RotationKey(sampler, timestamps, samplingRate, track.rotations, message);
            if (valid) {
                foreach (ref k; track.rotations) k.value = normalize(k.value);
            }
        } else if (targetPath == "scale") {
            valid = sampleChannel!ScaleKey(sampler, timestamps, samplingRate, track.scales, message);
        }
        return valid;
    }

    bool sampleChannel(K)(ref const GSampler sampler, ref const FloatView timestamps, float samplingRate,
                          ref K[] keys, ref string message) {
        enum uint comps = is(K == RotationKey) ? 4 : 3;
        auto output = floatView(sampler.output, comps);
        immutable size_t outputCount = accessorCount(sampler.output);
        bool valid;
        switch (sampler.interpolation) {
            case "LINEAR":
                valid = sampleLinear(output, outputCount, timestamps, keys, message);
                break;
            case "STEP":
                valid = sampleStep(output, outputCount, timestamps, keys, message);
                break;
            case "CUBICSPLINE":
                valid = sampleCubicSpline(output, outputCount, timestamps, samplingRate, keys, message);
                break;
            default:
                message = "Invalid or unknown interpolation type '" ~ sampler.interpolation ~ "'.";
                return false;
        }
        if (!valid) return false;

        foreach (i; 1 .. keys.length) {
            if (keys[i].time < keys[i - 1].time) {
                message = "gltf format error, keyframes are not sorted in increasing order.";
                return false;
            }
        }
        // Removes keyframes with strictly equal times, keeping the first one (std::unique).
        if (keys.length) {
            size_t w = 0;
            foreach (i; 1 .. keys.length) {
                if (keys[i].time != keys[w].time) keys[++w] = keys[i];
            }
            keys = keys[0 .. w + 1];
        }
        return true;
    }
}

enum inconsistentKeys = "gltf format error, inconsistent number of keys.";

auto valueAt(K)(ref const FloatView v, size_t i) {
    static if (is(K == RotationKey)) return v.quat(i);
    else return v.vec3(i);
}

bool sampleLinear(K)(ref const FloatView values, size_t count, ref const FloatView timestamps,
                     ref K[] keys, ref string message) {
    if (count == 0) {
        keys = null;
        return true;
    }
    if (values.count != count || timestamps.count != count) {
        message = inconsistentKeys;
        return false;
    }
    foreach (i; 0 .. count) keys ~= K(timestamps.at(i, 0), valueAt!K(values, i));
    return true;
}

bool sampleStep(K)(ref const FloatView values, size_t count, ref const FloatView timestamps,
                   ref K[] keys, ref string message) {
    if (count == 0) {
        keys = null;
        return true;
    }
    if (values.count != count || timestamps.count != count) {
        message = inconsistentKeys;
        return false;
    }
    keys = new K[count * 2 - 1];
    foreach (i; 0 .. count) {
        keys[i * 2] = K(timestamps.at(i, 0), valueAt!K(values, i));
        if (i < count - 1) {
            keys[i * 2 + 1] = K(nextTowardZero(timestamps.at(i + 1, 0)), valueAt!K(values, i));
        }
    }
    return true;
}

bool sampleCubicSpline(K)(ref const FloatView values, size_t outputCount, ref const FloatView timestamps,
                          float samplingRate, ref K[] keys, ref string message) {
    if (outputCount % 3 != 0) {
        message = inconsistentKeys;
        return false;
    }
    immutable size_t count = outputCount / 3;
    if (count == 0) {
        keys = null;
        return true;
    }
    if (values.count / 3 != count || timestamps.count != count) {
        message = inconsistentKeys;
        return false;
    }
    immutable float t0first = timestamps.at(0, 0);
    if (count == 1) {
        keys = [K(t0first, valueAt!K(values, 1))];
        return true;
    }
    auto fixed = FixedRateSamplingTime(timestamps.at(count - 1, 0) - t0first, samplingRate);
    keys = new K[fixed.numKeys];
    size_t k0 = 0;
    foreach (k; 0 .. fixed.numKeys) {
        immutable float time = fixed.time(k) + t0first;
        while (k0 + 2 < count && timestamps.at(k0 + 1, 0) < time) k0++;
        immutable float t0 = timestamps.at(k0, 0);
        immutable float t1 = timestamps.at(k0 + 1, 0);
        immutable float alpha = (time - t0) / (t1 - t0);
        immutable float dt = t1 - t0;
        const p0 = valueAt!K(values, k0 * 3 + 1);
        const m0 = mul(valueAt!K(values, k0 * 3 + 2), dt);
        const p1 = valueAt!K(values, (k0 + 1) * 3 + 1);
        const m1 = mul(valueAt!K(values, (k0 + 1) * 3), dt);
        keys[k] = K(time, hermite(alpha, p0, m0, p1, m1));
    }
    return true;
}

/// `nexttowardf(v, 0.f)`.
float nextTowardZero(float v) @trusted pure nothrow @nogc {
    if (v == 0.0f || v != v) return v;
    uint bits = *cast(uint*) &v;
    bits -= 1;
    return *cast(float*) &bits;
}

Vec3 mul(Vec3 v, float f) pure nothrow @nogc { return Vec3(v.x * f, v.y * f, v.z * f); }
Quat mul(Quat v, float f) pure nothrow @nogc { return Quat(v.x * f, v.y * f, v.z * f, v.w * f); }
Vec3 add(Vec3 a, Vec3 b) pure nothrow @nogc { return Vec3(a.x + b.x, a.y + b.y, a.z + b.z); }
Quat add(Quat a, Quat b) pure nothrow @nogc { return Quat(a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w); }

/// Upstream `SampleHermiteSpline`: `((p0 * a + m0 * b) + p1 * c) + m1 * d`.
T hermite(T)(float alpha, T p0, T m0, T p1, T m1) pure nothrow @nogc {
    immutable float t1 = alpha;
    immutable float t2 = alpha * alpha;
    immutable float t3 = t2 * alpha;
    immutable float a = 2.0f * t3 - 3.0f * t2 + 1.0f;
    immutable float b = t3 - 2.0f * t2 + t1;
    immutable float c = -2.0f * t3 + 3.0f * t2;
    immutable float d = t3 - t2;
    return add(add(add(mul(p0, a), mul(m0, b)), mul(p1, c)), mul(m1, d));
}

/// Upstream `Normalize(Quaternion)`: left-to-right squared length, `1 / sqrt`.
Quat normalize(Quat q) pure nothrow @nogc {
    immutable float sq = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    immutable float inv = 1.0f / sqrtf(sq);
    return Quat(q.x * inv, q.y * inv, q.z * inv, q.w * inv);
}

// --- Motion (import2ozz_track.cc `ProcessMotionTrack`) ----------------------------------------

MotionExtractor.Settings extractorSettings(const MotionComponentSettings c) pure nothrow @nogc {
    bool has(char ch) {
        foreach (x; c.components) if (x == ch) return true;
        return false;
    }
    return MotionExtractor.Settings(has('x'), has('y'), has('z'), c.reference, c.bake, c.loop);
}

bool buildMotionTrack(T)(ref const RawTrack!T src, const MotionComponentSettings c, out Track!T track,
                         ref string message) {
    RawTrack!T raw;
    if (c.optimize) {
        if (!optimizeTrack!T(c.tolerance, src, raw)) {
            message = "Failed to optimize motion track.";
            return false;
        }
    } else {
        raw.name = src.name;
        raw.keyframes = src.keyframes.dup;
    }
    if (!buildTrack(raw, track)) {
        message = "Failed to build motion track.";
        return false;
    }
    return true;
}

bool extractMotion(ref const RawAnimation anim, ref const Skeleton skeleton, const MotionSettings m,
                   ref ImportedFile[] files, out RawAnimation baked, ref string message) {
    if (skeleton.numJoints == 0) {
        message = "No joints found in skeleton.";
        return false;
    }
    MotionExtractor extractor;
    extractor.positionSettings = extractorSettings(m.position);
    extractor.rotationSettings = extractorSettings(m.rotation);
    if (m.jointName.length) {
        bool found;
        foreach (i; 0 .. skeleton.numJoints) {
            if (wildcardMatch(skeleton.jointName(i), m.jointName)) {
                extractor.rootJoint = i;
                found = true;
                break;
            }
        }
        if (!found) {
            message = "Root joint \"" ~ m.jointName ~ "\" not found in skeleton.";
            return false;
        }
    }
    immutable jointName = skeleton.jointName(extractor.rootJoint).idup;
    RawFloat3Track rawPosition;
    rawPosition.name = jointName ~ "-position";
    RawQuaternionTrack rawRotation;
    rawRotation.name = jointName ~ "-rotation";
    if (!extractor.extract(anim, skeleton, rawPosition, rawRotation, baked)) {
        message = "Failed to extract motion track.";
        return false;
    }
    Float3Track position;
    QuaternionTrack rotation;
    if (!buildMotionTrack(rawPosition, m.position, position, message)) return false;
    if (!buildMotionTrack(rawRotation, m.rotation, rotation, message)) return false;
    OutputArchive ar;
    saveTrack(ar, position);
    saveTrack(ar, rotation);
    files ~= ImportedFile(buildFilename(m.filename, anim.name), ar.data);
    return true;
}

// --- Export (import2ozz_anim.cc `Export`) --------------------------------------------------------

bool exportAnimation(ref RawAnimation raw, ref const Skeleton skeleton, const AnimImportSettings settings,
                     ref ImportedFile[] files, ref string message) {
    if (settings.optimize) {
        AnimationOptimizer optimizer;
        optimizer.setting = OptimizerSetting(settings.tolerance, settings.distance);
        foreach (ref o; settings.overrides) {
            foreach (j; 0 .. skeleton.numJoints) {
                if (!wildcardMatch(skeleton.jointName(j), o.name)) continue;
                // Upstream inserts into a map: the first matching pattern wins.
                if (j !in optimizer.jointOverrides) {
                    optimizer.jointOverrides[j] = OptimizerSetting(o.tolerance, o.distance);
                }
            }
        }
        RawAnimation optimized;
        if (!optimizer.optimize(raw, skeleton, optimized)) {
            message = "Failed to optimize animation.";
            return false;
        }
        raw = optimized;
    }
    if (settings.additive) {
        RawAnimation additive;
        immutable ok = settings.additiveReference == AdditiveReference.skeleton
            ? buildAdditive(raw, restPoseTransforms(skeleton), additive)
            : buildAdditive(raw, additive);
        if (!ok) {
            message = "Failed to make additive animation.";
            return false;
        }
        raw = additive;
    }
    Animation animation;
    if (!buildAnimation(raw, settings.iframeInterval, animation)) {
        message = "Failed to build runtime animation.";
        return false;
    }
    OutputArchive ar;
    saveAnimation(ar, animation);
    files ~= ImportedFile(buildFilename(settings.animationFilename, raw.name), ar.data);
    return true;
}

// --- Tests ---------------------------------------------------------------------------------------

version (unittest) {
    import engine.animation.testing : fixtureDir, loadFixture;

    immutable string[] models = ["rigged_simple", "box_animated", "interpolation_test", "cesium_man"];

    AnimImportSettings settingsFor(string set) {
        AnimImportSettings s;
        switch (set) {
            case "no_optimize": s.optimize = false; break;
            case "iframe0": s.iframeInterval = 0; break;
            case "rate60": s.samplingRate = 60; break;
            case "additive_anim": s.additive = true; break;
            case "motion": s.motion.enable = true; break;
            case "motion_loop":
                s.motion.enable = true;
                s.motion.position = MotionComponentSettings("xyz", MotionReference.absolute, false, true);
                s.motion.rotation = MotionComponentSettings("y", MotionReference.animation, false, true);
                break;
            case "additive_skel":
                s.additive = true;
                s.additiveReference = AdditiveReference.skeleton;
                break;
            case "override":
                s.tolerance = 0.0001f;
                s.distance = 0.5f;
                s.overrides = [JointOptimizationOverride("*", 0.01f, 0.05f)];
                break;
            default: break;
        }
        return s;
    }

    void checkSet(string model, string set) @trusted {
        import std.algorithm.iteration : filter, map;
        import std.algorithm.sorting : sort;
        import std.array : array;
        import std.file : dirEntries, SpanMode;
        import std.path : baseName;

        ImportedFile[] files;
        string message;
        immutable src = fixtureDir ~ "gltf/" ~ model ~ ".gltf";
        assert(importGltf(src, settingsFor(set), files, message), model ~ "/" ~ set ~ ": " ~ message);
        immutable dir = "offline/" ~ model ~ "/" ~ set ~ "/";
        auto expected = dirEntries(fixtureDir ~ dir, "*.ozz", SpanMode.shallow).map!(e => baseName(e.name)).array.sort.array;
        auto got = files.map!(f => f.name).array.sort.array;
        assert(got == expected, model ~ "/" ~ set ~ ": file set differs");
        foreach (ref f; files) {
            assert(f.data == loadFixture(dir ~ f.name), model ~ "/" ~ set ~ "/" ~ f.name ~ " differs");
        }
    }
}

unittest {
    foreach (model; models) {
        foreach (set; ["default", "no_optimize", "iframe0", "rate60", "override", "additive_anim", "additive_skel", "motion", "motion_loop"]) checkSet(model, set);
    }
}

unittest {
    // Engine layout: outputs prefixed by the source stem, written to disk.
    import std.file : exists, rmdirRecurse, tempDir;
    import std.path : buildPath;
    immutable dir = buildPath(tempDir, "dawnforge_gltf_import_test");
    string message;
    string[] written;
    assert(importGltfAnimations(fixtureDir ~ "gltf/rigged_simple.gltf", AnimImportSettings.forStem("rigged_simple"),
                                dir, message, written), message);
    assert(written.length == 2);
    assert(exists(buildPath(dir, "rigged_simple_skeleton.ozz")));
    assert(exists(buildPath(dir, "rigged_simple_animation_0.ozz")));
    () @trusted { rmdirRecurse(dir); }();
}

unittest {
    // Malformed inputs fail with a message instead of throwing.
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    static bool fails(string json) @trusted {
        immutable p = buildPath(tempDir, "dawnforge_bad.gltf");
        write(p, json);
        scope (exit) remove(p);
        ImportedFile[] files;
        string message;
        immutable ok = importGltf(p, AnimImportSettings.init, files, message);
        return !ok && message.length > 0;
    }

    assert(fails(`{"asset":{"version":"2.0"}}`));                                  // no scene
    assert(fails(`{"scenes":[{"nodes":[]}],"nodes":[]}`));                          // empty scene
    assert(fails(`{"scenes":[{"nodes":[0]}],"nodes":[{"children":[5]}]}`));         // bad child
    assert(fails(`not json`));
    // Channel whose sampler reads a missing accessor.
    assert(fails(`{"scenes":[{"nodes":[0]}],"nodes":[{"name":"a"}],"animations":[{"samplers":`
               ~ `[{"input":3,"output":4}],"channels":[{"sampler":0,"target":{"node":0,"path":"rotation"}}]}]}`));
    // Non-monotonic key times.
    assert(fails(`{"scenes":[{"nodes":[0]}],"nodes":[{"name":"a"}],`
               ~ `"buffers":[{"byteLength":32,"uri":"data:application/octet-stream;base64,AACAPwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}],`
               ~ `"bufferViews":[{"buffer":0,"byteLength":8},{"buffer":0,"byteOffset":8,"byteLength":24}],`
               ~ `"accessors":[{"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR","max":[1]},`
               ~ `{"bufferView":1,"componentType":5126,"count":2,"type":"VEC3"}],`
               ~ `"animations":[{"samplers":[{"input":0,"output":1}],"channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}]}]}`));
}
