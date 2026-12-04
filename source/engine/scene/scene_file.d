/// Dawnforge declarative scene format (`*.dfscene`, KDL subset) & validation.
///
/// Disk format holds entities (transforms as Euler degrees `rot=(p,y,r)` or
/// `quat=(x,y,z,w)`), visual/material/light/physics components, and scene
/// settings (gravity / IBL / fog). Geometry lives in `*.asset.json`.
/// GC is allowed (assets/scene layer).
///
/// Public facade re-exporting `engine.scene.file.*`.
module engine.scene.scene_file;

@safe:

public import engine.scene.file.types;
public import engine.scene.file.parse;
public import engine.scene.file.write;
public import engine.scene.file.validate;
public import engine.scene.file.tests;
