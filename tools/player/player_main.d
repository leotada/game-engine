/// Standalone game player & headless simulation CLI built on `engine.runtime.GameApp`
/// and `engine.devtools.SimHarness` (zero editor dependencies).
module tools.player.player_main;

import core.memory : GC;
import std.algorithm : canFind, max, sort;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.path : buildNormalizedPath;
import std.stdio : stderr, writefln, writeln;
import std.string : indexOf, split, strip;

import engine.core.log : err, info;
import engine.devtools.sim_harness : SimConfig, SimHarness;
import engine.devtools.world_oracle :
    ShotView, WorldReport, formatOracleJson, formatOracleText, parseShotView;
import engine.platform.input_script : InputPlayer, InputScript, loadInputScript;
import engine.runtime;

version (Symgc_cards) {
    /// Default runtime options when built with Symgc configurations: activate steadygc concurrent collector.
    extern (C) __gshared string[] rt_options = ["gcopt=gc:sdcq"];
}

@safe:

private struct PlayerCliOptions {
    string scenePath;
    bool sceneExplicit = false;
    bool headless = false;
    uint headlessFrames = 0;
    bool assertNoGc = false;
    bool renderHeadless = false;
    bool hotReloadEnabled = false;
    string inputsPath;
    ulong rngSeed = 42;
    bool seedExplicit = false;

    // Phase AI-4 simulation / oracle mode
    bool simMode = false;
    uint simFrames = 0;
    bool simFramesExplicit = false;
    float fixedDt = 1.0f / 60.0f;
    uint[] inspectAt;
    uint[] shotAt;
    uint shotW = 0;
    uint shotH = 0;
    ShotView[] shotViews;
    string outDir = "/tmp/df-sim";
    bool jsonOutput = false;
    bool assertNoWarnings = false;
    bool headlessGpu = false;
    float fallOutY = -50.0f;

    // Phase AI-8 live IPC mode
    bool ipcEnabled = false;
    string ipcPath;
    bool batchSimRequested = false;
}

int main(string[] args) {
    PlayerCliOptions opts;
    if (!parseArgs(args, opts))
        return 2;

    if (opts.scenePath.length == 0) {
        if (exists("assets/scenes/arena_01.dfscene"))
            opts.scenePath = "assets/scenes/arena_01.dfscene";
        else
            opts.scenePath = "assets/scenes/arena_01.scene.json";
    }

    if (opts.simMode && (!opts.ipcEnabled || opts.batchSimRequested))
        return runSimMode(opts);

    return runLegacyPlayerMode(opts);
}

private bool parseArgs(string[] args, out PlayerCliOptions opts) {
    opts.rngSeed = GameConfig.init.rngSeed;

    foreach (arg; args[1 .. $]) {
        if (arg == "--sim") {
            opts.simMode = true;
            opts.batchSimRequested = true;
        } else if (arg == "--ipc") {
            opts.ipcEnabled = true;
            opts.ipcPath = "/tmp/dawnforge.sock";
        } else if (arg.length > 6 && arg[0 .. 6] == "--ipc=") {
            opts.ipcEnabled = true;
            opts.ipcPath = arg[6 .. $];
            if (opts.ipcPath.length == 0) {
                errLine("player: empty --ipc= socket path");
                return false;
            }
        } else if (arg.length > 8 && arg[0 .. 8] == "--scene=") {
            opts.scenePath = arg[8 .. $];
            opts.sceneExplicit = true;
        } else if (arg.length > 18 && arg[0 .. 18] == "--headless-frames=") {
            if (!parseUint(arg[18 .. $], opts.headlessFrames)) {
                errLine("player: invalid --headless-frames value `" ~ arg[18 .. $] ~ "`");
                return false;
            }
            opts.headless = true;
        } else if (arg.length > 9 && arg[0 .. 9] == "--frames=") {
            if (!parseUint(arg[9 .. $], opts.simFrames)) {
                errLine("player: invalid --frames value `" ~ arg[9 .. $] ~ "`");
                return false;
            }
            opts.simFramesExplicit = true;
            opts.simMode = true;
            opts.batchSimRequested = true;
        } else if (arg.length > 5 && arg[0 .. 5] == "--dt=") {
            if (!parseFloat(arg[5 .. $], opts.fixedDt) || opts.fixedDt <= 0.0f) {
                errLine("player: invalid --dt value `" ~ arg[5 .. $] ~ "`");
                return false;
            }
            opts.simMode = true;
        } else if (arg.length > 7 && arg[0 .. 7] == "--seed=") {
            if (!parseUlong(arg[7 .. $], opts.rngSeed)) {
                errLine("player: invalid --seed value `" ~ arg[7 .. $] ~ "`");
                return false;
            }
            opts.seedExplicit = true;
        } else if (arg.length > 9 && arg[0 .. 9] == "--inputs=") {
            opts.inputsPath = arg[9 .. $];
        } else if (arg.length > 13 && arg[0 .. 13] == "--inspect-at=") {
            if (!parseUintList(arg[13 .. $], opts.inspectAt)) {
                errLine("player: invalid --inspect-at list `" ~ arg[13 .. $] ~ "`");
                return false;
            }
            opts.simMode = true;
            opts.batchSimRequested = true;
        } else if (arg.length > 10 && arg[0 .. 10] == "--shot-at=") {
            if (!parseUintList(arg[10 .. $], opts.shotAt)) {
                errLine("player: invalid --shot-at list `" ~ arg[10 .. $] ~ "`");
                return false;
            }
            opts.headlessGpu = true;
            opts.simMode = true;
            opts.batchSimRequested = true;
        } else if (arg.length > 12 && arg[0 .. 12] == "--shot-size=") {
            if (!parseShotSize(arg[12 .. $], opts.shotW, opts.shotH)) {
                errLine("player: invalid --shot-size (expected WxH) `" ~ arg[12 .. $] ~ "`");
                return false;
            }
            opts.simMode = true;
        } else if (arg.length > 13 && arg[0 .. 13] == "--shot-views=") {
            if (!parseShotViews(arg[13 .. $], opts.shotViews)) {
                errLine("player: invalid --shot-views (expected subset of main,top,side,iso) `" ~ arg[13 .. $] ~ "`");
                return false;
            }
            opts.simMode = true;
        } else if (arg.length > 6 && arg[0 .. 6] == "--out=") {
            opts.outDir = arg[6 .. $];
            opts.simMode = true;
        } else if (arg.length > 12 && arg[0 .. 12] == "--fall-out-y=") {
            if (!parseFloat(arg[12 .. $], opts.fallOutY)) {
                errLine("player: invalid --fall-out-y value `" ~ arg[12 .. $] ~ "`");
                return false;
            }
            opts.simMode = true;
        } else if (arg == "--json") {
            opts.jsonOutput = true;
            opts.simMode = true;
        } else if (arg == "--assert-no-gc") {
            opts.assertNoGc = true;
        } else if (arg == "--assert-no-warnings") {
            opts.assertNoWarnings = true;
            opts.simMode = true;
            opts.batchSimRequested = true;
        } else if (arg == "--headless-gpu") {
            opts.headlessGpu = true;
            opts.headless = true;
            opts.simMode = true;
        } else if (arg == "--render") {
            opts.renderHeadless = true;
        } else if (arg == "--hot-reload") {
            opts.hotReloadEnabled = true;
        } else {
            errLine("player: unknown argument `" ~ arg ~ "`");
            return false;
        }
    }

    if (opts.headless)
        opts.hotReloadEnabled = false;

    return true;
}

private int runSimMode(ref PlayerCliOptions opts) {
    if (opts.sceneExplicit && !exists(opts.scenePath)) {
        errLine("player: scene not found: " ~ opts.scenePath);
        return 2;
    }
    if (opts.inputsPath.length > 0 && !exists(opts.inputsPath)) {
        errLine("player: input script not found: " ~ opts.inputsPath);
        return 2;
    }

    uint maxScheduled = 0;
    foreach (f; opts.inspectAt) maxScheduled = max(maxScheduled, f);
    foreach (f; opts.shotAt) maxScheduled = max(maxScheduled, f);
    immutable uint totalFrames = opts.simFramesExplicit
        ? max(opts.simFrames, maxScheduled)
        : maxScheduled;

    if (opts.inspectAt.length == 0 && (opts.shotAt.length == 0 || opts.assertNoWarnings)) {
        opts.inspectAt ~= totalFrames;
    }

    if (opts.shotViews.length == 0) {
        opts.shotViews = [ShotView.main];
    }

    SimConfig cfg;
    if (exists(opts.scenePath))
        cfg.scenePath = opts.scenePath;
    cfg.fixedDt = opts.fixedDt;
    cfg.seed = opts.seedExplicit ? opts.rngSeed : 42;
    cfg.headlessGpu = opts.headlessGpu;
    cfg.enablePhysics = true;
    cfg.enableWater = false;
    cfg.assertNoGc = opts.assertNoGc;
    cfg.oracle.fallOutY = opts.fallOutY;
    cfg.oracle.assertNoGc = opts.assertNoGc;

    auto harness = SimHarness.create(cfg);
    scope (exit) harness.destroy();

    if (opts.inputsPath.length > 0) {
        auto st = harness.loadInputsFile(opts.inputsPath);
        if (!st.ok) {
            errLine(format("%s:%u: %s", opts.inputsPath, st.errorLine, st.message()));
            return 2;
        }
    }

    if (opts.headlessGpu && opts.assertNoGc) {
        // Warm up GPU pipelines without advancing physics or frame counter.
        immutable uint w = harness.game.viewportWidth();
        immutable uint h = harness.game.viewportHeight();
        immutable cam = harness.game.activeCamera(w, h);
        harness.game.renderView(cam, w, h);
    }

    if (opts.assertNoGc) {
        () @trusted { GC.collect(); }();
        harness.beginGcMeasure();
    }

    WorldReport[] reports;
    string[] shotLines;
    string[] shotJsonEntries;
    bool gcFailed = false;
    bool warningsFailed = false;

    void handleFrameCheckpoints(uint frameIdx) {
        immutable bool doInspect = opts.inspectAt.canFind(frameIdx);
        immutable bool doShot = opts.shotAt.canFind(frameIdx);
        if (!doInspect && !doShot)
            return;

        if (opts.assertNoGc)
            harness.pauseGcMeasure();

        if (doInspect) {
            auto rep = harness.inspect();
            if (opts.assertNoGc && rep.metrics.gcBytes > 0)
                gcFailed = true;
            if (opts.assertNoWarnings && rep.warnings.length > 0)
                warningsFailed = true;
            reports ~= rep;
        }

        if (doShot) {
            immutable string shotPath = buildNormalizedPath(
                opts.outDir, format("frame_%04u.png", frameIdx));
            auto sr = harness.captureViews(opts.shotViews, shotPath, opts.shotW, opts.shotH);
            if (!sr.ok) {
                errLine("player: failed to capture screenshot at frame " ~ frameIdx.to!string);
                warningsFailed = true;
            } else {
                immutable string line = format(
                    "shot: %s (%ux%u %s)",
                    sr.path(), sr.width, sr.height, sr.viewsLabel());
                shotLines ~= line;
                shotJsonEntries ~= format(
                    `{"frame":%u,"path":"%s","width":%u,"height":%u,"views":"%s"}`,
                    frameIdx, jsonEscape(sr.path()), sr.width, sr.height, jsonEscape(sr.viewsLabel()));
            }
        }

        if (opts.assertNoGc)
            harness.resumeGcMeasure();
    }

    handleFrameCheckpoints(0);
    foreach (f; 1 .. totalFrames + 1) {
        harness.stepFrame();
        handleFrameCheckpoints(f);
    }

    if (opts.assertNoGc && harness.measuredGcBytes() > 0)
        gcFailed = true;

    if (opts.jsonOutput) {
        string jsonOut = `{"ok":` ~ ((!gcFailed && !warningsFailed) ? "true" : "false")
            ~ `,"reports":[`;
        foreach (i, ref r; reports) {
            if (i > 0) jsonOut ~= ",";
            jsonOut ~= formatOracleJson(r);
        }
        jsonOut ~= `],"shots":[`;
        foreach (i, s; shotJsonEntries) {
            if (i > 0) jsonOut ~= ",";
            jsonOut ~= s;
        }
        jsonOut ~= `]}`;
        writeln(jsonOut);
    } else {
        foreach (i, ref r; reports) {
            if (i > 0) writeln();
            writeln(stripTailNewline(formatOracleText(r)));
        }
        foreach (s; shotLines) {
            writeln(s);
        }
    }

    return (gcFailed || warningsFailed) ? 1 : 0;
}

private __gshared bool gLiveSignalStop = false;

private bool liveSignalStopped() nothrow @nogc @trusted {
    return gLiveSignalStop;
}

version (Posix) {
    private extern (C) void onLiveIpcSignal(int) nothrow @nogc @system {
        gLiveSignalStop = true;
    }
}

private void installLiveSignalHandlers() nothrow @nogc @trusted {
    version (Posix) {
        import core.stdc.signal : signal, SIGINT, SIGTERM;
        signal(SIGINT, &onLiveIpcSignal);
        signal(SIGTERM, &onLiveIpcSignal);
    }
}

private int runLegacyPlayerMode(ref PlayerCliOptions opts) {
    if (opts.ipcEnabled) {
        version (NoLiveIpc) {
            errLine("player: --ipc is disabled in this build (NoLiveIpc)");
            return 2;
        } else version (StaticSDLDeps) {
            errLine("player: --ipc is disabled in static release builds");
            return 2;
        }
    }

    InputScript inputScript;
    InputPlayer inputPlayer;
    bool hasInputs = false;
    if (opts.inputsPath.length > 0) {
        auto st = loadInputScript(opts.inputsPath, inputScript);
        if (!st.ok) {
            err("Player: failed to load input script %s:%u: %s",
                opts.inputsPath, st.errorLine, st.message());
            return 2;
        }
        hasInputs = true;
    }

    info("Player: launching scene %s (headless=%s)",
        opts.scenePath, opts.headless ? "true" : "false");

    GameConfig cfg;
    cfg.title = "Game Player";
    cfg.headless = opts.headless;
    cfg.enableGpu = !opts.headless || opts.renderHeadless || opts.headlessGpu;
    cfg.enablePhysics = true;
    cfg.enableWater = cfg.enableGpu && !opts.headless;
    cfg.hotReload = opts.hotReloadEnabled;
    cfg.rngSeed = opts.rngSeed;
    cfg.fixedDt = opts.fixedDt;
    if (opts.ipcEnabled)
        cfg.ipcPath = opts.ipcPath;
    if (exists(opts.scenePath))
        cfg.initialScene = opts.scenePath;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();

    if (opts.ipcEnabled) {
        if (!game.hasLiveIpc()) {
            errLine("player: failed to start live IPC server on `" ~ opts.ipcPath ~ "`");
            return 2;
        }
        installLiveSignalHandlers();
        if (cfg.headless && cfg.enableGpu) {
            while (game.running() && !liveSignalStopped()) {
                game.stepFrame(cfg.fixedDt);
            }
        } else {
            game.run((ref GameApp g, float dt) {
                if (liveSignalStopped()) g.close();
            });
        }
        info("Player: exited cleanly.");
        return 0;
    }

    if (opts.headless && !opts.renderHeadless) {
        info("Player: running %u headless frames...", opts.headlessFrames);
        ulong gcBefore = 0;
        if (opts.assertNoGc) {
            () @trusted { GC.collect(); gcBefore = GC.stats().allocatedInCurrentThread; }();
        }

        foreach (frameIdx; 0 .. opts.headlessFrames) {
            if (hasInputs) {
                game.input.beginFrame();
                inputPlayer.applyFrame(frameIdx, game.input, inputScript);
            }
            game.stepFixed(1.0f / 60.0f);
        }

        if (opts.assertNoGc) {
            immutable ulong delta = () @trusted { return GC.stats().allocatedInCurrentThread; }() - gcBefore;
            writefln("GC allocations over %u frames in Standalone Player: %u bytes",
                opts.headlessFrames, delta);
            assert(delta == 0, "GC allocations detected in standalone player frame loop!");
        }

        info("Player: headless test completed successfully!");
        return 0;
    }

    if (opts.renderHeadless) {
        enum WARMUP = 5;
        foreach (_; 0 .. WARMUP)
            game.stepFrame(1.0f / 60.0f);

        ulong gcBefore = 0;
        if (opts.assertNoGc) {
            () @trusted { GC.collect(); gcBefore = GC.stats().allocatedInCurrentThread; }();
        }

        foreach (frameIdx; 0 .. opts.headlessFrames) {
            game.stepFrame(1.0f / 60.0f, (ref GameApp g, float dt) {
                if (hasInputs)
                    inputPlayer.applyFrame(frameIdx, g.input, inputScript);
            });
        }

        if (opts.assertNoGc) {
            immutable ulong delta = () @trusted { return GC.stats().allocatedInCurrentThread; }() - gcBefore;
            writefln("GC allocations over %u rendered frames in Standalone Player: %u bytes (%u models loaded)",
                opts.headlessFrames, delta, game.renderer.loadedAssetCount());
            assert(delta == 0, "GC allocations detected in standalone player render loop!");
        }

        info("Player: rendered headless test completed successfully!");
        return 0;
    }

    game.run();
    info("Player: exited cleanly.");
    return 0;
}

private void errLine(string msg) @trusted {
    stderr.writeln(msg);
}

private string stripTailNewline(string s) pure nothrow @nogc {
    while (s.length > 0 && (s[$ - 1] == '\n' || s[$ - 1] == '\r'))
        s = s[0 .. $ - 1];
    return s;
}

private bool parseUint(string s, out uint val) pure {
    if (s.length == 0) return false;
    try {
        val = s.to!uint();
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseUlong(string s, out ulong val) pure {
    if (s.length == 0) return false;
    try {
        val = s.to!ulong();
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseFloat(string s, out float val) pure {
    if (s.length == 0) return false;
    try {
        val = s.to!float();
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseUintList(string csv, out uint[] vals) {
    if (csv.length == 0) return false;
    foreach (part; csv.split(',')) {
        uint v = 0;
        if (!parseUint(part.strip(), v))
            return false;
        vals ~= v;
    }
    return vals.length > 0;
}

private bool parseShotSize(string s, out uint w, out uint h) pure {
    immutable sep = s.indexOf('x');
    if (sep <= 0 || sep + 1 >= s.length) return false;
    if (!parseUint(s[0 .. sep], w) || !parseUint(s[sep + 1 .. $], h))
        return false;
    return w > 0 && h > 0;
}

private bool parseShotViews(string csv, out ShotView[] views) {
    if (csv.length == 0) return false;
    foreach (part; csv.split(',')) {
        ShotView v;
        if (!parseShotView(part.strip(), v))
            return false;
        views ~= v;
    }
    return views.length > 0;
}

private string jsonEscape(scope const(char)[] s) pure @safe {
    string outStr;
    foreach (char c; s) {
        switch (c) {
            case '"':  outStr ~= `\"`; break;
            case '\\': outStr ~= `\\`; break;
            case '\n': outStr ~= `\n`; break;
            case '\r': outStr ~= `\r`; break;
            case '\t': outStr ~= `\t`; break;
            default:   outStr ~= c; break;
        }
    }
    return outStr;
}
