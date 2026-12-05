/// AssetDatabase: 128-bit GUID mapping, .meta sidecar persistence, and asset tracking.
module engine.project.asset_db;

import std.file : exists, readText, write, rename, remove, dirEntries, SpanMode, isFile;
import std.path : buildPath, extension, baseName, dirName;
import engine.project.asset_ref : AssetGuid;
import engine.core.log : info, warn, err;
import engine.animation.offline.gltf_import : gltfHasAnimations;
import engine.animation.offline.ozz_cache : gltfAnimationSettings, ozzCacheStale, refreshOzzCache;
import engine.animation.offline.settings : AnimImportSettings, settingsToKdlNode;
import engine.scene.kdl : KdlDocument, KdlNode, formatKdl, parseKdl;
import engine.scene.kdl_utils : addProp, dupNode, findChild, findDocNode, makeKdlNode, tryPropStr;

@safe:

struct AssetMeta {
    AssetGuid guid;
    string importer = "binary";
    KdlNode settings = KdlNode("settings");
}

struct AssetDatabase {
    AssetGuid[string] pathToGuid;
    string[string] guidToPath; // hex string -> path
    AssetMeta[string] guidToMeta;

    void scanAssets(string rootDir = "assets") @trusted {
        pathToGuid.clear();
        guidToPath.clear();
        guidToMeta.clear();

        if (!exists(rootDir)) return;

        try {
            // Collected first: animation imports below add files to the tree being walked.
            string[] paths;
            foreach (entry; dirEntries(rootDir, SpanMode.depth)) {
                if (!entry.isFile) continue;
                string path = entry.name;
                if (path.length >= 5 && path[$ - 5 .. $] == ".meta") continue;
                paths ~= path;
            }
            foreach (path; paths) registerOrImportAsset(path);
            foreach (path; paths) {
                if (detectImporter(path) != "gltf" || !animationsStale(path)) continue;
                string message;
                string[] written;
                if (!importAnimations(path, message, written)) continue;
                foreach (w; written) {
                    if (w !in pathToGuid) registerOrImportAsset(w);
                }
            }
        } catch (Exception e) {
            err("AssetDatabase: scan failed: %s", e.msg);
        }

        info("AssetDatabase: scanned %d assets", cast(int) pathToGuid.length);
    }

    AssetGuid getGuid(string path) const {
        if (auto p = path in pathToGuid) return *p;
        return AssetGuid.init;
    }

    string getPath(AssetGuid guid) const {
        string hex = guid.toString();
        if (auto p = hex in guidToPath) return *p;
        return null;
    }

    bool moveAsset(string oldPath, string newPath) @trusted {
        if (!exists(oldPath)) return false;
        string metaOld = oldPath ~ ".meta";
        string metaNew = newPath ~ ".meta";

        try {
            rename(oldPath, newPath);
            if (exists(metaOld)) {
                rename(metaOld, metaNew);
            }
        } catch (Exception e) {
            err("AssetDatabase: failed to move asset from %s to %s: %s", oldPath, newPath, e.msg);
            return false;
        }

        if (auto g = oldPath in pathToGuid) {
            auto guid = *g;
            pathToGuid.remove(oldPath);
            pathToGuid[newPath] = guid;
            guidToPath[guid.toString()] = newPath;
        }

        info("AssetDatabase: moved asset from %s to %s", oldPath, newPath);
        return true;
    }

    bool deleteAsset(string path) @trusted {
        if (!exists(path)) return false;
        string metaPath = path ~ ".meta";

        try {
            remove(path);
            if (exists(metaPath)) remove(metaPath);
        } catch (Exception e) {
            err("AssetDatabase: failed to delete asset %s: %s", path, e.msg);
            return false;
        }

        if (auto g = path in pathToGuid) {
            auto guid = *g;
            pathToGuid.remove(path);
            guidToPath.remove(guid.toString());
            guidToMeta.remove(guid.toString());
        }

        info("AssetDatabase: deleted asset %s", path);
        return true;
    }

    /// Native glTF animation import settings of `gltfPath`: its `.meta` `settings.animation`
    /// object, else the defaults. Outputs are named `<stem>_skeleton.ozz`, `<stem>_<clip>.ozz`.
    AnimImportSettings animationSettings(string gltfPath) {
        return gltfAnimationSettings(gltfPath);
    }

    /// Imports the skeleton and clips of `gltfPath` into `.ozz` files next to it, with the
    /// settings of its `.meta`. `written` lists the archives produced.
    bool importAnimations(string gltfPath, out string message, out string[] written) @trusted {
        if (!refreshOzzCache(gltfPath, message, written)) {
            err("AssetDatabase: animation import failed: %s", message);
            return false;
        }
        info("AssetDatabase: imported %d animation archives from %s", cast(int) written.length, gltfPath);
        return true;
    }

    /// True when the `.ozz` cache of `gltfPath` is missing or older than the glTF or its `.meta`.
    bool animationsStale(string gltfPath) {
        return ozzCacheStale(gltfPath);
    }

    private void registerOrImportAsset(string assetPath) @trusted {
        string metaPath = assetPath ~ ".meta";
        AssetMeta meta;

        if (exists(metaPath)) {
            // Load existing .meta
            try {
                string text = readText(metaPath);
                auto doc = parseKdl(text);
                auto root = findDocNode(doc, "meta");
                if (root is null) throw new Exception("missing meta node");
                string g;
                if (tryPropStr(*root, "guid", g))
                    meta.guid = AssetGuid.fromString(g);
                tryPropStr(*root, "importer", meta.importer);
                if (auto s = findChild(*root, "settings"))
                    meta.settings = dupNode(*s);
            } catch (Exception e) {
                warn("AssetDatabase: corrupt meta for %s, regenerating", assetPath);
                meta.guid = AssetGuid.generate();
                meta.importer = detectImporter(assetPath);
                writeMeta(metaPath, meta);
            }
        } else {
            // Create new .meta sidecar
            meta.guid = AssetGuid.generate();
            meta.importer = detectImporter(assetPath);
            meta.settings = makeKdlNode("settings");
            if (meta.importer == "gltf" && gltfHasAnimations(assetPath)) {
                import std.path : stripExtension;
                meta.settings.children ~= settingsToKdlNode(AnimImportSettings.forStem(baseName(stripExtension(assetPath))));
            }
            writeMeta(metaPath, meta);
        }

        pathToGuid[assetPath] = meta.guid;
        string hex = meta.guid.toString();
        guidToPath[hex] = assetPath;
        guidToMeta[hex] = meta;
    }

    private static void writeMeta(string metaPath, const ref AssetMeta meta) @trusted {
        KdlNode root = makeKdlNode("meta");
        addProp(root, "guid", meta.guid.toString());
        addProp(root, "importer", meta.importer);
        if (meta.settings.props.length > 0 || meta.settings.children.length > 0) {
            KdlNode s = dupNode(meta.settings);
            s.name = "settings";
            root.children ~= s;
        }
        KdlDocument doc;
        doc.nodes = [root];
        try {
            write(metaPath, formatKdl(doc));
        } catch (Exception e) {
            err("AssetDatabase: failed to write meta %s: %s", metaPath, e.msg);
        }
    }

    static string detectImporter(string path) pure nothrow {
        if (path.length >= 8 && path[$ - 8 .. $] == ".dfscene") return "scene";
        if (path.length >= 11 && path[$ - 11 .. $] == ".prefab.kdl") return "prefab";
        if (path.length >= 13 && path[$ - 13 .. $] == ".material.kdl") return "material";
        if (path.length >= 10 && path[$ - 10 .. $] == ".asset.kdl") return "model";
        if (path.length >= 12 && path[$ - 12 .. $] == ".splines.kdl") return "splines";
        if (path.length >= 9 && path[$ - 9 .. $] == ".tune.kdl") return "tunables";

        string ext = extension(path);
        switch (ext) {
            case ".gltf":
            case ".glb":
                return "gltf";
            case ".png":
            case ".jpg":
            case ".jpeg":
            case ".bmp":
            case ".tga":
            case ".ktx2":
                return "image";
            case ".wav":
            case ".ogg":
            case ".mp3":
                return "audio";
            case ".ozz":
                // Skeleton, animation or track archive (ozz-animation runtime format); the
                // archive tag inside the file says which, see engine.animation.
                return "ozz";
            case ".navmesh":
                return "navmesh";
            case ".d":
                return "script";
            default:
                return "binary";
        }
    }
}

unittest {
    import std.file : mkdirRecurse, rmdirRecurse, write, exists;
    import std.path : buildPath;

    string testDir = "build/test_assets";
    if (exists(testDir)) rmdirRecurse(testDir);
    mkdirRecurse(testDir);
    scope(exit) {
        if (exists(testDir)) rmdirRecurse(testDir);
    }

    string file1 = buildPath(testDir, "test.png");
    write(file1, "fake png content");

    AssetDatabase db;
    db.scanAssets(testDir);

    auto guid1 = db.getGuid(file1);
    assert(!guid1.isNull());
    assert(db.getPath(guid1) == file1);
    assert(exists(file1 ~ ".meta"));

    // Test moving asset
    string file2 = buildPath(testDir, "moved.png");
    assert(db.moveAsset(file1, file2));
    assert(!exists(file1));
    assert(exists(file2));
    assert(exists(file2 ~ ".meta"));
    assert(db.getGuid(file2) == guid1);
    assert(db.getPath(guid1) == file2);

    // Test deleting asset
    assert(db.deleteAsset(file2));
    assert(!exists(file2));
    assert(!exists(file2 ~ ".meta"));
    assert(db.getGuid(file2).isNull());
}

unittest {
    assert(AssetDatabase.detectImporter("assets/char/skeleton.ozz") == "ozz");
    assert(AssetDatabase.detectImporter("assets/char/walk.ozz") == "ozz");
    assert(AssetDatabase.detectImporter("assets/char/walk.gltf") == "gltf");
}

unittest {
    // A glTF with animations gets its .ozz archives generated next to it, with settings in .meta.
    import std.file : copy, mkdirRecurse, rmdirRecurse, exists, timeLastModified;
    import std.path : buildPath;

    string dir = "build/test_assets_anim";
    if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) if (exists(dir)) rmdirRecurse(dir);
    copy("assets/animation/test/gltf/rigged_simple.gltf", buildPath(dir, "rigged_simple.gltf"));

    AssetDatabase db;
    db.scanAssets(dir);
    immutable skel = buildPath(dir, "rigged_simple_skeleton.ozz");
    immutable clip = buildPath(dir, "rigged_simple_animation_0.ozz");
    assert(exists(skel) && exists(clip));
    assert(db.getGuid(skel) != AssetGuid.init && db.getGuid(clip) != AssetGuid.init);
    auto metaDoc = parseKdl(readText(buildPath(dir, "rigged_simple.gltf.meta")));
    auto metaRoot = findDocNode(metaDoc, "meta");
    assert(metaRoot !is null);
    auto metaSettings = findChild(*metaRoot, "settings");
    auto metaAnim = metaSettings !is null ? findChild(*metaSettings, "animation") : null;
    assert(metaAnim !is null);
    import engine.scene.kdl_utils : propBoolOr;
    assert(propBoolOr(*metaAnim, "optimize"));
    assert(!db.animationsStale(buildPath(dir, "rigged_simple.gltf")));

    // Rescanning keeps the up-to-date outputs untouched.
    immutable t = timeLastModified(skel);
    db.scanAssets(dir);
    assert(timeLastModified(skel) == t);
}
