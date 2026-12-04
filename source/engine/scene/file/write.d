/// Canonical KDL serialization entry point for `*.dfscene`.
module engine.scene.file.write;

import std.file : write;

import engine.scene.file.types : SceneFile;
import engine.scene.scene_kdl : sceneToKdl;

@safe:

/// Write canonical `.dfscene` KDL to disk.
void saveSceneFile(string path, const ref SceneFile scene) {
    write(path, sceneToKdl(scene));
}
