/// File & text loading entry points for `*.dfscene` (KDL).
module engine.scene.file.parse;

import engine.scene.file.types : SceneFile;
import engine.scene.scene_kdl : parseSceneKdl, parseSceneKdlWithSpans, SceneKdlParseResult;

@safe:

private string readSceneText(string path) {
    version (NoAssetPak) {
        import std.file : readText;
        return readText(path);
    } else {
        import std.exception : enforce;
        import engine.assets.pak : readAssetBytes;
        ubyte[] bytes;
        enforce(readAssetBytes(path, bytes), "scene file not found: " ~ path);
        return () @trusted { return cast(string) bytes; }();
    }
}

/// Read and parse a `*.dfscene` from the mounted GEPK pak or disk.
SceneFile loadSceneFile(string path) {
    return parseSceneKdl(readSceneText(path));
}

/// Read and parse a `*.dfscene` from the mounted GEPK pak or disk, returning exact `SourceSpan`s and parse issues.
SceneKdlParseResult loadSceneFileWithSpans(string path) {
    return parseSceneKdlWithSpans(readSceneText(path), path);
}

/// Parse scene text (`*.dfscene` KDL).
SceneFile parseSceneText(string text) {
    return parseSceneKdl(text);
}
