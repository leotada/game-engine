/// `.ozz` archives as a cache of their source glTF/GLB (plan-ozz-animation-port.md §15).
///
/// A glTF `<stem>.gltf` with animations owns `<stem>_skeleton.ozz`, `<stem>_<clip>.ozz` and
/// `<stem>_<clip>_motion_track.ozz` next to it. The cache is stale when the skeleton archive is
/// missing or older than the glTF, its `.meta` sidecar or its `<stem>.bin` buffer. Development
/// builds refresh it when an archive is loaded (`engine.animation.ecs.assets`); the exporter
/// refreshes every cache before bundling a release. Import-time only, GC allowed.
module engine.animation.offline.ozz_cache;

import engine.animation.offline.gltf_import : gltfHasAnimations, importGltfAnimations;
import engine.animation.offline.settings : AnimImportSettings, settingsFromKdlNode;

@safe:

/// The `.ozz` archives' common prefix for a glTF: `<dir>/<stem>`.
string ozzStemPath(string gltfPath) pure {
    import std.path : stripExtension;
    return stripExtension(gltfPath);
}

/// Import settings of `gltfPath`: the `settings.animation` object of its `.meta` sidecar, else
/// the defaults. Outputs follow `AnimImportSettings.forStem`. Throws on a malformed `.meta`.
AnimImportSettings gltfAnimationSettings(string gltfPath) @trusted {
    import std.file : exists, readText;
    import std.path : baseName, stripExtension;
    import engine.scene.kdl : parseKdl;
    import engine.scene.kdl_utils : findChild, findDocNode;
    immutable stem = baseName(stripExtension(gltfPath));
    immutable meta = gltfPath ~ ".meta";
    if (exists(meta)) {
        auto doc = parseKdl(readText(meta));
        if (auto root = findDocNode(doc, "meta")) {
            if (auto s = findChild(*root, "settings")) {
                if (auto a = findChild(*s, "animation"))
                    return settingsFromKdlNode(*a, stem);
            }
        }
    }
    return AnimImportSettings.forStem(stem);
}

/// True when the cache of `gltfPath` must be regenerated: its skeleton archive is older than the
/// glTF, its `.meta` or its `<stem>.bin`, or `wanted` (an archive the caller is about to load) is
/// missing, or there is no cache yet for a glTF with animations. An existing cache whose source
/// became unreadable is stale too, so the refresh fails instead of the old archives being used.
bool ozzCacheStale(string gltfPath, string wanted = null) @trusted {
    import std.file : exists, timeLastModified;
    immutable stem = ozzStemPath(gltfPath);
    immutable skeleton = stem ~ "_skeleton.ozz";
    try {
        if (!exists(skeleton)) return gltfHasAnimations(gltfPath);
        if (wanted.length && !exists(wanted)) return true;
        immutable t = timeLastModified(skeleton);
        foreach (src; [gltfPath, gltfPath ~ ".meta", stem ~ ".bin"]) {
            if (exists(src) && timeLastModified(src) > t) return true;
        }
        return false;
    } catch (Exception) {
        return true;
    }
}

/// Regenerates the cache of `gltfPath` with its `.meta` settings; `written` lists the archives.
bool refreshOzzCache(string gltfPath, out string message, out string[] written) @trusted {
    import std.path : dirName;
    AnimImportSettings settings;
    try {
        settings = gltfAnimationSettings(gltfPath);
    } catch (Exception e) {
        message = gltfPath ~ ".meta: " ~ e.msg;
        return false;
    }
    if (!importGltfAnimations(gltfPath, settings, dirName(gltfPath), message, written)) {
        message = gltfPath ~ ": " ~ message;
        return false;
    }
    // A source stamped in the future (clock skew, files copied from another machine) would keep
    // the fresh cache stale and re-import it on every load: never date the cache before a source.
    try {
        import std.file : exists, setTimes, timeLastModified;
        immutable stem = ozzStemPath(gltfPath);
        immutable skeleton = stem ~ "_skeleton.ozz";
        auto newest = timeLastModified(skeleton);
        foreach (src; [gltfPath, gltfPath ~ ".meta", stem ~ ".bin"]) {
            if (exists(src) && timeLastModified(src) > newest) newest = timeLastModified(src);
        }
        if (newest > timeLastModified(skeleton)) setTimes(skeleton, newest, newest);
    } catch (Exception) {
    }
    return true;
}

/// The glTF/GLB an archive comes from: the file next to `ozzPath` whose stem, followed by `_`,
/// is the longest prefix of the archive's name. Null when there is none.
string findGltfSource(string ozzPath) @trusted {
    import std.algorithm.searching : startsWith;
    import std.file : dirEntries, exists, isDir, SpanMode;
    import std.path : baseName, dirName, extension, stripExtension;
    immutable dir = dirName(ozzPath);
    immutable name = baseName(ozzPath);
    string best;
    size_t bestLen;
    try {
        if (!exists(dir) || !isDir(dir)) return null;
        foreach (e; dirEntries(dir, SpanMode.shallow)) {
            if (!e.isFile) continue;
            immutable ext = extension(e.name);
            if (ext != ".gltf" && ext != ".glb") continue;
            immutable stem = baseName(stripExtension(e.name));
            if (stem.length > bestLen && name.startsWith(stem ~ "_")) {
                best = e.name;
                bestLen = stem.length;
            }
        }
    } catch (Exception) {
        return null;
    }
    return best;
}

/// Development hook for archive loaders: if `ozzPath` is generated from a glTF whose cache is
/// stale, regenerates it first. True when nothing had to be done or the refresh succeeded.
bool refreshOzzFor(string ozzPath, out string message) {
    immutable src = findGltfSource(ozzPath);
    if (src is null || !ozzCacheStale(src, ozzPath)) return true;
    string[] written;
    return refreshOzzCache(src, message, written);
}

/// Refreshes every stale cache under `rootDir` (recursive). Returns false if any import failed;
/// `messages` holds one line per failure, `written` every archive produced.
bool refreshOzzCaches(string rootDir, out string[] messages, out string[] written) @trusted {
    import std.file : dirEntries, exists, SpanMode;
    import std.path : extension;
    if (!exists(rootDir)) return true;
    string[] sources;
    foreach (e; dirEntries(rootDir, SpanMode.depth)) {
        if (!e.isFile) continue;
        immutable ext = extension(e.name);
        if (ext == ".gltf" || ext == ".glb") sources ~= e.name;
    }
    bool ok = true;
    foreach (src; sources) {
        if (!ozzCacheStale(src)) continue;
        string message;
        string[] w;
        if (refreshOzzCache(src, message, w)) {
            written ~= w;
        } else {
            messages ~= message;
            ok = false;
        }
    }
    return ok;
}

version (unittest) {
    import engine.animation.testing : fixtureDir;

    /// A fresh `build/<name>` directory holding a copy of `rigged_simple.gltf` as `hero.gltf`.
    string scratchWithHero(string name) @trusted {
        import std.file : copy, exists, mkdirRecurse, rmdirRecurse;
        import std.path : buildPath;
        immutable dir = buildPath("build", name);
        if (exists(dir)) rmdirRecurse(dir);
        mkdirRecurse(dir);
        copy(fixtureDir ~ "gltf/rigged_simple.gltf", buildPath(dir, "hero.gltf"));
        return dir;
    }
}

unittest {
    import std.file : exists, rmdirRecurse, setTimes, timeLastModified, write;
    import std.path : buildPath;
    import core.time : seconds;

    immutable dir = scratchWithHero("ozz_cache_test");
    scope (exit) () @trusted { rmdirRecurse(dir); }();
    immutable gltf = buildPath(dir, "hero.gltf");
    immutable skel = buildPath(dir, "hero_skeleton.ozz");
    immutable clip = buildPath(dir, "hero_animation_0.ozz");

    // Source lookup: longest stem followed by '_'.
    assert(findGltfSource(clip) == gltf);
    assert(findGltfSource(buildPath(dir, "heroic_skeleton.ozz")) is null);
    assert(findGltfSource(buildPath("does", "not", "exist.ozz")) is null);

    // Missing cache: the loader hook generates it.
    assert(ozzCacheStale(gltf));
    string message;
    assert(refreshOzzFor(clip, message), message);
    assert(exists(skel) && exists(clip));
    assert(!ozzCacheStale(gltf));

    // A newer glTF makes it stale again; the hook regenerates it.
    () @trusted {
        immutable t = timeLastModified(skel);
        setTimes(gltf, t + 5.seconds, t + 5.seconds);
    }();
    assert(ozzCacheStale(gltf));
    assert(refreshOzzFor(skel, message), message);
    assert(!ozzCacheStale(gltf));

    // A newer .meta with new settings is picked up (clip filter matching nothing: no clip file).
    write(gltf ~ ".meta", "meta guid=\"\" importer=\"gltf\" {\n    settings {\n        animation clip=\"nothing\"\n    }\n}\n");
    () @trusted {
        immutable t = timeLastModified(skel);
        setTimes(gltf ~ ".meta", t + 5.seconds, t + 5.seconds);
    }();
    () @trusted { import std.file : remove; remove(clip); }();
    string[] messages, written;
    assert(refreshOzzCaches(dir, messages, written));
    assert(written.length == 1 && exists(skel) && !exists(clip));

    // A broken source fails loudly instead of leaving the old cache in use.
    write(gltf, "{ not json");
    () @trusted {
        immutable t = timeLastModified(skel);
        setTimes(gltf, t + 10.seconds, t + 10.seconds);
    }();
    assert(ozzCacheStale(gltf));
    assert(!refreshOzzFor(skel, message) && message.length > 0);
    assert(!refreshOzzCaches(dir, messages, written) && messages.length == 1);

    // A glTF without animations and without a cache is left alone.
    write(buildPath(dir, "prop.gltf"), `{"asset":{"version":"2.0"},"scenes":[{"nodes":[]}]}`);
    assert(!ozzCacheStale(buildPath(dir, "prop.gltf")));
}
