/// Developer tooling — in-engine debug gizmos and overlay.
///
/// This is the "editor tooling" layer: immediate-mode 3D line drawing
/// (GizmoRenderer) and a text overlay with frame stats and named labels
/// (DebugOverlay). Built on top of the existing renderer + TextRenderer.
module engine.devtools;

public import engine.devtools.anim_overlay;
public import engine.devtools.contact_sheet;
public import engine.devtools.gizmos;
public import engine.devtools.overlay;
public import engine.devtools.profiler;
public import engine.devtools.sim_harness;
public import engine.devtools.world_oracle;

version (NoLiveIpc) {
} else version (StaticSDLDeps) {
} else {
    public import engine.devtools.live_ipc;
}
