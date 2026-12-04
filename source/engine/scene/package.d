/// Scene management — camera, graph, lights, and batched 3D renderers.
/// Scene disk format (`*.scene.json`) lives here; world spawn/load is
/// in `engine.runtime.scene_load` (re-exported by `engine.editor`).
module engine.scene;

public import engine.scene.camera;
public import engine.scene.controllers;
public import engine.scene.graph;
public import engine.scene.light;
public import engine.scene.lighting_presets;
public import engine.scene.scene3d;
public import engine.scene.scene3d_textured;
public import engine.scene.pipeline_warmup;
// scene_file (ED-7 format); gated so headless physics configs can exclude it.
version (NoSceneFile) {
} else {
    public import engine.scene.kdl;
    public import engine.scene.scene_kdl;
    public import engine.scene.scene_file;
    public import engine.scene.streamer;
}
public import engine.scene.spatial_grid;
public import engine.scene.static_instances;
