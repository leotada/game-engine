/// ED-6 lights UI: inspector Light section, Scene IBL preset panel, UBO +
/// shadow-caster budget hint formatting (core lighting types/packing live in `engine.runtime.lighting`).
module engine.editor.light_panel;

import engine.core.log : warn;
import engine.ecs.store : EntityId;
import engine.editor.selection : noSelection;
import engine.editor.ui :
    UiContext, UiRect, checkbox, combo, label, panel, separator, sliderFloat;
public import engine.runtime.lighting;
import engine.scene.light :
    Light, LightType, MAX_DIR_LIGHTS, MAX_DIR_SHADOW_CASTERS, MAX_POINT_LIGHTS,
    MAX_POINT_SHADOW_CASTERS, MAX_SPOT_LIGHTS, MAX_SPOT_SHADOW_CASTERS;

@safe:

/// Persistent UI state for Scene + Light inspector widgets.
struct LightPanelState {
    bool lightTypeOpen = false;
    bool iblPresetOpen = false;
    SceneLightSettings scene;
    /// Last budget-warning string length (for unit tests / debug).
    uint lastWarnFlags = 0;
}

enum uint WarnUboOverflow = 1;
enum uint WarnShadowBudget = 2;
enum uint WarnTypeChangeBlocked = 4;

// ---------------------------------------------------------------------------
// Budget hint formatting (stack buffer, no GC)
// ---------------------------------------------------------------------------

/// Write a short budget summary into `buf`. Returns slice length.
size_t formatLightBudgetHint(ref const LightBudgetCounts c, scope char[] buf)
        nothrow @nogc {
    size_t n = 0;
    void put(char ch) {
        if (n < buf.length) buf[n++] = ch;
    }
    void putStr(scope const(char)[] s) {
        foreach (ch; s) put(ch);
    }
    void putU(uint v) {
        char[10] dig = void;
        size_t nd = 0;
        if (v == 0) {
            dig[nd++] = '0';
        } else {
            while (v > 0 && nd < dig.length) {
                dig[nd++] = cast(char)('0' + (v % 10));
                v /= 10;
            }
        }
        foreach_reverse (i; 0 .. nd) put(dig[i]);
    }

    putStr("Lts d");
    putU(c.dir); put('/'); putU(MAX_DIR_LIGHTS);
    putStr(" p");
    putU(c.point); put('/'); putU(MAX_POINT_LIGHTS);
    putStr(" s");
    putU(c.spot); put('/'); putU(MAX_SPOT_LIGHTS);
    return n;
}

size_t formatShadowBudgetHint(ref const LightBudgetCounts c, scope char[] buf)
        nothrow @nogc {
    size_t n = 0;
    void put(char ch) {
        if (n < buf.length) buf[n++] = ch;
    }
    void putStr(scope const(char)[] s) {
        foreach (ch; s) put(ch);
    }
    void putU(uint v) {
        char[10] dig = void;
        size_t nd = 0;
        if (v == 0) {
            dig[nd++] = '0';
        } else {
            while (v > 0 && nd < dig.length) {
                dig[nd++] = cast(char)('0' + (v % 10));
                v /= 10;
            }
        }
        foreach_reverse (i; 0 .. nd) put(dig[i]);
    }

    putStr("Sh d");
    putU(c.dirShadows); put('/'); putU(MAX_DIR_SHADOW_CASTERS);
    putStr(" p");
    putU(c.pointShadows); put('/'); putU(MAX_POINT_SHADOW_CASTERS);
    putStr(" s");
    putU(c.spotShadows); put('/'); putU(MAX_SPOT_SHADOW_CASTERS);
    return n;
}

// ---------------------------------------------------------------------------
// Inspector — Light section
// ---------------------------------------------------------------------------

/// Draw Light component fields for the selected entity. Returns true if changed.
bool drawLightInspectorSection(W)(
    ref UiContext ui,
    ref W world,
    EntityId id,
    ref LightPanelState state
) {
    if (id == noSelection || !world.alive(id) || !world.has!Light(id))
        return false;

    separator(ui);
    label(ui, "Light");

    auto light = world.get!Light(id);
    bool changed = false;
    state.lastWarnFlags = 0;

    immutable budgets = countLightBudgets(world);
    {
        char[64] hint = void;
        immutable hn = formatLightBudgetHint(budgets, hint[]);
        label(ui, hint[0 .. hn]);
        immutable sn = formatShadowBudgetHint(budgets, hint[]);
        label(ui, hint[0 .. sn]);
    }

    int lt = cast(int) light.type;
    if (lt < 0) lt = 0;
    if (lt > 2) lt = 2;
    scope const(char[])[] types = ["directional", "point", "spot"];
    if (combo(ui, "Type", types, lt, state.lightTypeOpen)) {
        immutable newType = cast(LightType) lt;
        if (canChangeLightType(world, id, newType)) {
            light.type = newType;
            // Drop shadow if new type has no free caster slot.
            if (light.castShadows && !canEnableCastShadows(world, newType, id)) {
                light.castShadows = 0;
                state.lastWarnFlags |= WarnShadowBudget;
                warn("castShadows cleared after light type change (budget)");
            }
            world.set(id, light);
            changed = true;
        } else {
            state.lastWarnFlags |= WarnTypeChangeBlocked;
            warn("Light type change blocked: UBO budget full for that type");
        }
    }

    if (sliderFloat(ui, "Color R", light.color[0], 0, 1)) changed = true;
    if (sliderFloat(ui, "Color G", light.color[1], 0, 1)) changed = true;
    if (sliderFloat(ui, "Color B", light.color[2], 0, 1)) changed = true;
    if (sliderFloat(ui, "Intensity", light.intensity, 0, 40)) changed = true;

    if (light.type == LightType.directional) {
        if (sliderFloat(ui, "Ortho radius", light.range, 1, 100))
            changed = true;
    } else {
        if (sliderFloat(ui, "Range", light.range, 0.1f, 100))
            changed = true;
    }

    if (light.type == LightType.spot) {
        if (sliderFloat(ui, "Inner cone", light.innerConeDeg, 1, 80))
            changed = true;
        if (sliderFloat(ui, "Outer cone", light.outerConeDeg, 1, 89))
            changed = true;
        if (light.outerConeDeg < light.innerConeDeg)
            light.outerConeDeg = light.innerConeDeg;
    }

    bool castSh = light.castShadows != 0;
    if (checkbox(ui, "Cast shadows", castSh)) {
        if (!trySetCastShadows(world, id, light, castSh))
            state.lastWarnFlags |= WarnShadowBudget;
        changed = true;
    }

    if (changed)
        world.set(id, light);
    return changed;
}

// ---------------------------------------------------------------------------
// Scene panel (IBL preset)
// ---------------------------------------------------------------------------

/// Draw Scene settings (IBL preset + intensity). Returns true if changed.
bool drawScenePanel(W)(
    ref UiContext ui,
    UiRect area,
    ref LightPanelState state
) {
    panel(ui, "Scene", area);
    bool changed = false;

    label(ui, "IBL");
    int preset = cast(int) state.scene.iblPreset;
    if (preset < 0) preset = 0;
    if (preset > 4) preset = 4;
    scope const(char[])[] names = [
        "defaultSky", "studio", "outdoor", "dusk", "night"
    ];
    if (combo(ui, "Preset", names, preset, state.iblPresetOpen)) {
        state.scene.iblPreset = cast(IblPreset) preset;
        changed = true;
    }
    if (sliderFloat(ui, "IBL intensity", state.scene.iblIntensity, 0, 4))
        changed = true;
    if (sliderFloat(ui, "Dir shadow R", state.scene.dirShadowRadius, 1, 80))
        changed = true;
    {
        bool csm = state.scene.shadowCascades > 0;
        if (checkbox(ui, "Cascaded shadows", csm)) {
            state.scene.shadowCascades = csm ? 4 : 0;
            changed = true;
        }
        if (csm && sliderFloat(ui, "Shadow distance", state.scene.shadowDistance, 10, 1000))
            changed = true;
        if (csm && checkbox(ui, "Debug cascades", state.scene.debugCascades))
            changed = true;
    }
    if (checkbox(ui, "Fog", state.scene.fog.enabled))
        changed = true;
    if (state.scene.fog.enabled) {
        if (sliderFloat(ui, "Fog density", state.scene.fog.density, 0, 0.05f))
            changed = true;
        if (sliderFloat(ui, "Fog falloff", state.scene.fog.heightFalloff, 0, 0.5f))
            changed = true;
        if (sliderFloat(ui, "Fog base", state.scene.fog.heightBase, -50, 200))
            changed = true;
    }

    separator(ui);
    label(ui, "Limits");
    {
        char[48] line = void;
        size_t n = 0;
        void put(char c) { if (n < line.length) line[n++] = c; }
        void putStr(scope const(char)[] s) { foreach (ch; s) put(ch); }
        void putU(uint v) {
            char[10] dig = void;
            size_t nd = 0;
            if (v == 0) dig[nd++] = '0';
            else while (v > 0 && nd < dig.length) {
                dig[nd++] = cast(char)('0' + (v % 10));
                v /= 10;
            }
            foreach_reverse (i; 0 .. nd) put(dig[i]);
        }
        putStr("dir/pt/sp ");
        putU(MAX_DIR_LIGHTS); put('/'); putU(MAX_POINT_LIGHTS); put('/'); putU(MAX_SPOT_LIGHTS);
        label(ui, line[0 .. n]);
        n = 0;
        putStr("sh ");
        putU(MAX_DIR_SHADOW_CASTERS); put('/'); putU(MAX_POINT_SHADOW_CASTERS); put('/'); putU(MAX_SPOT_SHADOW_CASTERS);
        label(ui, line[0 .. n]);
    }
    return changed;
}

/// Compact Scene block for embedding under Hierarchy (no outer panel chrome).
bool drawSceneSettingsInline(ref UiContext ui, ref LightPanelState state) {
    separator(ui);
    label(ui, "Scene / IBL");
    bool changed = false;
    int preset = cast(int) state.scene.iblPreset;
    if (preset < 0) preset = 0;
    if (preset > 4) preset = 4;
    scope const(char[])[] names = [
        "defaultSky", "studio", "outdoor", "dusk", "night"
    ];
    if (combo(ui, "IBL preset", names, preset, state.iblPresetOpen)) {
        state.scene.iblPreset = cast(IblPreset) preset;
        changed = true;
    }
    if (sliderFloat(ui, "IBL inten.", state.scene.iblIntensity, 0, 4))
        changed = true;
    return changed;
}

@safe unittest {
    import engine.editor.components : EditorWorld;
    import engine.math.vec : Vec3;
    import engine.scene.graph : Transform;

    EditorWorld world;
    LightPanelState panel;

    assert(canSpawnAnyLight(world));

    auto a = world.spawn();
    world.set(a, Transform(Vec3(0, 2, 0)));
    world.set(a, defaultLightForSpawn(world));
    assert(world.has!Light(a));
    assert(world.has!Transform(a));

    // Fill directional slot — second dir spawn must fail via canSpawn.
    assert(!canSpawnLightType(world, LightType.directional));

    auto b = world.spawn();
    Light point = Light.init;
    point.type = LightType.point;
    world.set(b, Transform(Vec3(1, 2, 0)));
    world.set(b, point);

    auto counts = countLightBudgets(world);
    assert(counts.dir == 1);
    assert(counts.point == 1);

    char[64] buf = void;
    immutable n = formatLightBudgetHint(counts, buf[]);
    assert(n > 0);

    auto la = world.get!Light(a);
    assert(trySetCastShadows(world, a, la, true));
    world.set(a, la);

    auto packed = packLightsFromWorld(world, panel.scene);
    assert(packed.dirEnabled);
    assert(packed.pointCount == 1);
}
