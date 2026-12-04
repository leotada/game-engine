/// File & text loading entry points for `*.dfscene` (KDL).
module engine.scene.file.parse;

import std.file : readText;

import engine.scene.file.types : SceneFile;
import engine.scene.scene_kdl : parseSceneKdl, parseSceneKdlWithSpans, SceneKdlParseResult;

@safe:

/// Read and parse a `*.dfscene` from disk.
SceneFile loadSceneFile(string path) {
    return parseSceneKdl(readText(path));
}

/// Read and parse a `*.dfscene` from disk, returning exact `SourceSpan`s and parse issues.
SceneKdlParseResult loadSceneFileWithSpans(string path) {
    return parseSceneKdlWithSpans(readText(path), path);
}

/// Parse scene text (`*.dfscene` KDL).
SceneFile parseSceneText(string text) {
    return parseSceneKdl(text);
}
