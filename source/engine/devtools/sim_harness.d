/// Reusable headless simulation harness (`SimHarness`) combining `GameApp`,
/// deterministic `InputScript` playback, `WorldOracle` inspection, and multi-view PNG capture.
module engine.devtools.sim_harness;

import core.memory : GC;
import core.time : MonoTime;
import std.algorithm : min;

import engine.devtools.contact_sheet : saveContactSheetPng;
import engine.devtools.world_oracle :
    FixedText, OracleOptions, ShotView, WorldReport, buildShotCamera,
    formatOracleText, inspectWorld, shotViewName;
import engine.gpu.frame_stats : gpuFrameStats;
import engine.math.vec : Vec3;
import engine.platform.input_script :
    InputPlayer, InputScript, InputScriptStatus, loadInputScript, parseInputScript;
import engine.runtime.game_app : GameApp, GameConfig;
import engine.scene.camera : Camera;

@safe:

/// Startup configuration for `SimHarness.create`.
struct SimConfig {
    FixedText!512 scenePathBuf;
    float fixedDt = 1.0f / 60.0f;
    ulong seed = 42;
    bool headlessGpu = false;
    uint width = 1280;
    uint height = 720;
    bool enablePhysics = true;
    bool enableWater = false;
    bool assertNoGc = false;
    OracleOptions oracle;

    @property const(char)[] scenePath() const return pure nothrow @nogc {
        return scenePathBuf.slice();
    }

    @property void scenePath(scope const(char)[] p) pure nothrow @nogc {
        scenePathBuf.set(p);
    }
}

/// Output metadata for a saved contact sheet or single-view screenshot.
struct ShotResult {
    bool ok = false;
    FixedText!512 pathBuf;
    uint width = 0;
    uint height = 0;
    FixedText!64 viewsLabelBuf;

    const(char)[] path() const return pure nothrow @nogc {
        return pathBuf.slice();
    }

    const(char)[] viewsLabel() const return pure nothrow @nogc {
        return viewsLabelBuf.slice();
    }
}

/// Deterministic headless simulation runner for tests and `df sim` / `dawnforge-player`.
struct SimHarness {
    GameApp game;
    InputScript script;
    InputPlayer inputPlayer;
    bool hasInputs = false;
    SimConfig config;
    uint currentFrame = 0;
    double simTimeSec = 0.0;
    double lastFrameMs = 0.0;
    ulong gcBytesAccum = 0;
    ulong gcStartBytes = 0;
    bool gcMeasuring = false;

    @disable this(this);

    ~this() {
        destroy();
    }

    /// Initialize `GameApp` in headless CPU or headless GPU mode from `cfg`.
    static SimHarness create(SimConfig cfg) @trusted {
        SimHarness h;
        h.config = cfg;

        GameConfig gcfg;
        gcfg.title = "Dawnforge Sim";
        gcfg.headless = true;
        gcfg.enableGpu = cfg.headlessGpu;
        gcfg.enablePhysics = cfg.enablePhysics;
        gcfg.enableWater = cfg.enableWater && cfg.headlessGpu;
        gcfg.hotReload = false;
        gcfg.width = cfg.width > 0 ? cfg.width : 1280;
        gcfg.height = cfg.height > 0 ? cfg.height : 720;
        gcfg.fixedDt = cfg.fixedDt > 0.0f ? cfg.fixedDt : (1.0f / 60.0f);
        gcfg.rngSeed = cfg.seed;
        if (cfg.scenePath().length > 0)
            gcfg.initialScene = cfg.scenePath().idup;

        h.game = GameApp.create(gcfg);
        return h;
    }

    /// Load (or reload) a `.dfscene` file into the simulation world and reset frame counters.
    void loadScene(string path) @trusted {
        config.scenePath = path;
        game.loadScene(path);
        currentFrame = 0;
        simTimeSec = 0.0;
        lastFrameMs = 0.0;
        gcBytesAccum = 0;
        gcStartBytes = 0;
        gcMeasuring = false;
        inputPlayer = InputPlayer.init;
    }

    /// Parse inline `.inputs` script text into `script`.
    InputScriptStatus feedInputs(scope const(char)[] scriptText) @trusted {
        auto st = parseInputScript(scriptText, script);
        hasInputs = st.ok && script.length > 0;
        inputPlayer = InputPlayer.init;
        return st;
    }

    /// Load a `.inputs` script file from disk.
    InputScriptStatus loadInputsFile(string path) @trusted {
        auto st = loadInputScript(path, script);
        hasInputs = st.ok && script.length > 0;
        inputPlayer = InputPlayer.init;
        return st;
    }

    /// Start (or reset) thread-local GC allocation measurement for the frame loop.
    void beginGcMeasure() nothrow @nogc @trusted {
        gcBytesAccum = 0;
        gcStartBytes = GC.stats().allocatedInCurrentThread;
        gcMeasuring = true;
    }

    /// Pause GC measurement around diagnostic inspection / PNG readback I/O.
    void pauseGcMeasure() nothrow @nogc @trusted {
        if (!gcMeasuring)
            return;
        immutable cur = GC.stats().allocatedInCurrentThread;
        if (cur > gcStartBytes)
            gcBytesAccum += (cur - gcStartBytes);
        gcMeasuring = false;
    }

    /// Resume GC measurement after diagnostic I/O.
    void resumeGcMeasure() nothrow @nogc @trusted {
        if (gcMeasuring)
            return;
        gcStartBytes = GC.stats().allocatedInCurrentThread;
        gcMeasuring = true;
    }

    /// Total GC bytes allocated across measured frame steps.
    ulong measuredGcBytes() const nothrow @nogc @trusted {
        ulong total = gcBytesAccum;
        if (gcMeasuring) {
            immutable cur = GC.stats().allocatedInCurrentThread;
            if (cur > gcStartBytes)
                total += (cur - gcStartBytes);
        }
        return total;
    }

    /// Advance the simulation by one deterministic fixed step.
    void stepFrame(
        scope void delegate(ref GameApp, float) onUpdate = null,
        scope void delegate(ref GameApp, float) onFixedUpdate = null
    ) @trusted {
        immutable float dt = config.fixedDt > 0.0f ? config.fixedDt : (1.0f / 60.0f);
        immutable t0 = MonoTime.currTime;

        if (game.hasGpu()) {
            immutable uint frameIdx = currentFrame;
            game.stepFrame(dt, onUpdate, onFixedUpdate, (ref GameApp g) {
                if (hasInputs)
                    inputPlayer.applyFrame(frameIdx, g.input, script);
            });
        } else {
            game.input.beginFrame();
            if (hasInputs)
                inputPlayer.applyFrame(currentFrame, game.input, script);
            game.stepFixed(dt);
            if (onFixedUpdate !is null)
                onFixedUpdate(game, dt);
            if (onUpdate !is null)
                onUpdate(game, dt);
        }

        immutable t1 = MonoTime.currTime;
        lastFrameMs = cast(double) (t1 - t0).total!"usecs" / 1000.0;
        currentFrame++;
        simTimeSec += dt;
    }

    /// Advance `count` frames deterministically.
    void stepFrames(
        uint count,
        scope void delegate(ref GameApp, float) onUpdate = null,
        scope void delegate(ref GameApp, float) onFixedUpdate = null
    ) @trusted {
        foreach (_; 0 .. count) {
            stepFrame(onUpdate, onFixedUpdate);
        }
    }

    /// Inspect the current world state with the Textual World Oracle.
    WorldReport inspect() @trusted {
        OracleOptions opts = config.oracle;
        opts.frame = currentFrame;
        opts.timeSec = simTimeSec;
        opts.dt = config.fixedDt > 0.0f ? config.fixedDt : (1.0f / 60.0f);
        opts.seed = config.seed;
        opts.frameMs = lastFrameMs;
        opts.assertNoGc = config.assertNoGc;
        opts.gcBytes = measuredGcBytes();
        opts.viewportW = game.hasGpu() ? game.viewportWidth() : (config.width > 0 ? config.width : 1280);
        opts.viewportH = game.hasGpu() ? game.viewportHeight() : (config.height > 0 ? config.height : 720);
        opts.draws = game.hasGpu() ? gpuFrameStats().draws : 0;
        opts.hasLightingPreset = game.lights.hasLightingPreset;

        return inspectWorld(game.world, opts, game.hasGpu() ? &game.renderer : null);
    }

    /// Render and save one view (`512x288` default) or a 2×2 multi-view contact sheet (`768x432` default).
    ShotResult captureViews(
        const(ShotView)[] views,
        string outPath,
        uint targetW = 0,
        uint targetH = 0
    ) @trusted {
        ShotResult res;
        if (!game.hasGpu() || outPath.length == 0)
            return res;

        static immutable ShotView[1] defaultViews = [ShotView.main];
        const(ShotView)[] activeViews = views.length > 0 ? views : defaultViews[];
        if (activeViews.length > 4)
            activeViews = activeViews[0 .. 4];

        if (targetW == 0 || targetH == 0) {
            if (activeViews.length == 1) {
                targetW = 512;
                targetH = 288;
            } else {
                targetW = 768;
                targetH = 432;
            }
        }

        immutable uint vpW = game.viewportWidth();
        immutable uint vpH = game.viewportHeight();
        immutable float aspect = vpH > 0 ? cast(float) vpW / cast(float) vpH : (16.0f / 9.0f);

        auto rep = inspect();
        immutable Camera mainCam = game.activeCamera(vpW, vpH);

        const(ubyte)[][] buffers;
        uint capW = 0, capH = 0;

        foreach (v; activeViews) {
            immutable Camera cam = buildShotCamera(
                v, mainCam, rep.sceneBoundsMin, rep.sceneBoundsMax, rep.hasSceneBounds, aspect);
            game.app.requestCapture();
            if (!game.renderView(cam, vpW, vpH))
                return res;
            uint cw = 0, ch = 0;
            auto px = game.app.readCapture(cw, ch);
            if (px.length == 0 || cw == 0 || ch == 0)
                return res;
            if (capW == 0) {
                capW = cw;
                capH = ch;
            }
            buffers ~= px;
        }

        if (!saveContactSheetPng(outPath, buffers, capW, capH, targetW, targetH))
            return res;

        res.ok = true;
        res.pathBuf.set(outPath);
        if (activeViews.length == 1) {
            res.width = targetW;
            res.height = targetH;
        } else {
            res.width = (targetW / 2) * 2;
            res.height = (targetH / 2) * 2;
        }

        string label;
        foreach (i, v; activeViews) {
            if (i > 0) label ~= ",";
            label ~= shotViewName(v);
        }
        res.viewsLabelBuf.set(label);
        return res;
    }

    void destroy() @trusted {
        script.clear();
        game.destroy();
    }
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("sim_harness: dynamic Box settles onto floor with zero warnings and >=2 visible")
@safe unittest {
    import engine.runtime.builder : worldBuilder;
    import engine.runtime.components : Name;
    import engine.scene.graph : Transform;

    SimConfig cfg;
    cfg.headlessGpu = false;
    cfg.enablePhysics = true;
    cfg.seed = 42;
    cfg.assertNoGc = true;

    auto harness = SimHarness.create(cfg);
    scope (exit) harness.destroy();

    auto b = worldBuilder(harness.game.world, true);
    b.spawnCamera("main_cam").at(0.0f, 4.0f, 9.0f).lookAt(0.0f, 0.5f, 0.0f).fovDeg(55.0f).current();
    b.spawnDirLight("sun").at(0.0f, 8.0f, 0.0f);
    b.spawn("Floor").at(0.0f, -0.5f, 0.0f).cube(12.0f, 1.0f, 12.0f).staticBox();
    immutable boxId = b.spawn("Box").at(0.0f, 2.5f, 0.0f).cube(1.0f, 1.0f, 1.0f).dynamicBox().id();
    b.spawn("Sphere").at(2.0f, 0.5f, 0.0f).sphere(0.5f);
    harness.game.syncPhysics();

    harness.stepFrames(90);

    immutable boxY = harness.game.world.get!Transform(boxId).position.y;
    assert(boxY >= 0.40f && boxY <= 0.65f, "expected Box to settle onto Floor around y=0.5");

    auto rep = harness.inspect();
    assert(rep.warnings.length == 0);
    assert(rep.metrics.visibleEntities >= 2);
}

@("sim_harness: arena_01.dfscene SourceOrigin provenance and deterministic replay")
@safe unittest {
    import std.algorithm.searching : canFind;
    import engine.scene.graph : Transform;

    Transform[] runOnce() {
        SimConfig cfg;
        cfg.scenePath = "assets/scenes/arena_01.dfscene";
        cfg.headlessGpu = false;
        cfg.enablePhysics = true;
        cfg.seed = 1337;

        auto harness = SimHarness.create(cfg);
        scope (exit) harness.destroy();

        auto st = harness.feedInputs("0 key_down w\n15 key_press space\n30 key_up w\n");
        assert(st.ok);

        harness.stepFrames(60);

        auto rep = harness.inspect();
        assert(rep.metrics.visibleEntities >= 2);
        immutable txt = formatOracleText(rep);
        assert(txt.canFind("[arena_01.dfscene:"));

        Transform[] outTransforms;
        foreach (e; harness.game.world.query!Transform()) {
            if (harness.game.world.alive(e))
                outTransforms ~= harness.game.world.get!Transform(e);
        }
        return outTransforms;
    }

    auto t1 = runOnce();
    auto t2 = runOnce();
    assert(t1.length > 0 && t1.length == t2.length);
    foreach (i; 0 .. t1.length) {
        assert(t1[i].position == t2[i].position);
        assert(t1[i].rotation == t2[i].rotation);
        assert(t1[i].scale == t2[i].scale);
    }
}

@("sim_harness: detects FELL_OUT_OF_WORLD and NAN_TRANSFORM anomalies")
@safe unittest {
    import std.algorithm.searching : canFind;
    import engine.devtools.world_oracle : OracleWarningCode;
    import engine.runtime.builder : worldBuilder;

    SimConfig cfg;
    cfg.headlessGpu = false;
    cfg.enablePhysics = true;

    auto harness = SimHarness.create(cfg);
    scope (exit) harness.destroy();

    auto b = worldBuilder(harness.game.world, true);
    b.spawnCamera("cam").at(0.0f, 3.0f, 8.0f).lookAt(0.0f, 0.0f, 0.0f).current();
    b.spawnDirLight("sun");
    b.spawn("FallenBox").at(0.0f, -100.0f, 0.0f).cube().dynamicBox();
    b.spawn("BrokenBox").at(float.nan, 1.0f, 0.0f).cube();
    harness.game.syncPhysics();

    auto rep = harness.inspect();
    assert(rep.warnings.canFind!(w => w.code == OracleWarningCode.fellOutOfWorld));
    assert(rep.warnings.canFind!(w => w.code == OracleWarningCode.nanTransform));
}
