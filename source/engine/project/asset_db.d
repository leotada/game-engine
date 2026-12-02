/// AssetDatabase: 128-bit GUID mapping, .meta sidecar persistence, and asset tracking.
module engine.project.asset_db;

import std.file : exists, readText, write, rename, remove, dirEntries, SpanMode, isFile;
import std.path : buildPath, extension, baseName, dirName;
import std.json : JSONValue, parseJSON, JSONType;
import engine.project.asset_ref : AssetGuid;
import engine.core.log : info, warn, err;
import engine.animation.offline.gltf_import : gltfHasAnimations, importGltfAnimations;
import engine.animation.offline.settings : AnimImportSettings, settingsFromJson, settingsToJson;

@safe:

struct AssetMeta {
    AssetGuid guid;
    string importer = "binary";
    JSONValue settings;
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
    AnimImportSettings animationSettings(string gltfPath) @trusted {
        import std.path : stripExtension;
        immutable stem = baseName(stripExtension(gltfPath));
        if (auto g = gltfPath in pathToGuid) {
            if (auto m = (*g).toString() in guidToMeta) {
                if (m.settings.type == JSONType.object) {
                    if (auto a = "animation" in m.settings.object) return settingsFromJson(*a, stem);
                }
            }
        }
        return AnimImportSettings.forStem(stem);
    }

    /// Imports the skeleton and clips of `gltfPath` into `.ozz` files next to it, with the
    /// settings of its `.meta`. `written` lists the archives produced.
    bool importAnimations(string gltfPath, out string message, out string[] written) @trusted {
        AnimImportSettings settings;
        try {
            settings = animationSettings(gltfPath);
        } catch (Exception e) {
            message = e.msg;
            err("AssetDatabase: bad animation settings for %s: %s", gltfPath, e.msg);
            return false;
        }
        if (!importGltfAnimations(gltfPath, settings, dirName(gltfPath), message, written)) {
            err("AssetDatabase: animation import of %s failed: %s", gltfPath, message);
            return false;
        }
        info("AssetDatabase: imported %d animation archives from %s", cast(int) written.length, gltfPath);
        return true;
    }

    /// True when `gltfPath` has animations and its skeleton archive is missing or older than the
    /// glTF or its `.meta`.
    bool animationsStale(string gltfPath) @trusted {
        import std.file : timeLastModified;
        import std.path : stripExtension;
        immutable skel = buildPath(dirName(gltfPath), baseName(stripExtension(gltfPath)) ~ "_skeleton.ozz");
        try {
            if (exists(skel)) {
                immutable t = timeLastModified(skel);
                immutable meta = gltfPath ~ ".meta";
                if (t >= timeLastModified(gltfPath) && (!exists(meta) || t >= timeLastModified(meta))) return false;
            }
        } catch (Exception) {
        }
        return gltfHasAnimations(gltfPath);
    }

    private void registerOrImportAsset(string assetPath) @trusted {
        string metaPath = assetPath ~ ".meta";
        AssetMeta meta;

        if (exists(metaPath)) {
            // Load existing .meta
            try {
                string text = readText(metaPath);
                JSONValue root = parseJSON(text);
                if ("guid" in root && root["guid"].type == JSONType.string) {
                    meta.guid = AssetGuid.fromString(root["guid"].str);
                }
                if ("importer" in root && root["importer"].type == JSONType.string) {
                    meta.importer = root["importer"].str;
                }
                if ("settings" in root) {
                    meta.settings = root["settings"];
                }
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
            meta.settings = JSONValue(string[string].init);
            if (meta.importer == "gltf" && gltfHasAnimations(assetPath)) {
                import std.path : stripExtension;
                meta.settings["animation"] = settingsToJson(AnimImportSettings.forStem(baseName(stripExtension(assetPath))));
            }
            writeMeta(metaPath, meta);
        }

        pathToGuid[assetPath] = meta.guid;
        string hex = meta.guid.toString();
        guidToPath[hex] = assetPath;
        guidToMeta[hex] = meta;
    }

    private static void writeMeta(string metaPath, const ref AssetMeta meta) @trusted {
        JSONValue root = JSONValue(string[string].init);
        root["guid"] = JSONValue(meta.guid.toString());
        root["importer"] = JSONValue(meta.importer);
        root["settings"] = meta.settings.type != JSONType.null_ ? meta.settings : JSONValue(string[string].init);
        try {
            write(metaPath, root.toPrettyString());
        } catch (Exception e) {
            err("AssetDatabase: failed to write meta %s: %s", metaPath, e.msg);
        }
    }

    static string detectImporter(string path) pure nothrow {
        if (path.length >= 11 && path[$ - 11 .. $] == ".scene.json") return "scene";
        if (path.length >= 12 && path[$ - 12 .. $] == ".prefab.json") return "prefab";
        if (path.length >= 14 && path[$ - 14 .. $] == ".material.json") return "material";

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
    assert(readText(buildPath(dir, "rigged_simple.gltf.meta")).parseJSON["settings"]["animation"]["optimize"].boolean);
    assert(!db.animationsStale(buildPath(dir, "rigged_simple.gltf")));

    // Rescanning keeps the up-to-date outputs untouched.
    immutable t = timeLastModified(skel);
    db.scanAssets(dir);
    assert(timeLastModified(skel) == t);
}
