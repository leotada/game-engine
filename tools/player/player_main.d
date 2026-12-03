/// Standalone game player entrypoint built on `engine.runtime.GameApp` (zero editor dependencies).
module tools.player.player_main;

import core.memory : GC;
import std.file : exists;
import std.stdio : writefln;

import engine.core.log : err, info;
import engine.platform.input_script : InputPlayer, InputScript, loadInputScript;
import engine.runtime;

version (Symgc_cards) {
    /// Default runtime options when built with Symgc configurations: activate steadygc concurrent collector.
    extern (C) __gshared string[] rt_options = ["gcopt=gc:sdcq"];
}

@safe:

void main(string[] args) {
    string scenePath = "assets/scenes/arena_01.dfscene";
    bool headless = false;
    uint headlessFrames = 0;
    bool assertNoGc = false;
    bool renderHeadless = false;
    bool hotReloadEnabled = false;
    string inputsPath;
    ulong rngSeed = GameConfig.init.rngSeed;

    foreach (arg; args[1 .. $]) {
        if (arg.length > 8 && arg[0 .. 8] == "--scene=") {
            scenePath = arg[8 .. $];
        } else if (arg.length > 18 && arg[0 .. 18] == "--headless-frames=") {
            import std.conv : to;
            headless = true;
            headlessFrames = arg[18 .. $].to!uint();
        } else if (arg.length > 7 && arg[0 .. 7] == "--seed=") {
            import std.conv : to;
            rngSeed = arg[7 .. $].to!ulong();
        } else if (arg.length > 9 && arg[0 .. 9] == "--inputs=") {
            inputsPath = arg[9 .. $];
        } else if (arg == "--assert-no-gc") {
            assertNoGc = true;
        } else if (arg == "--render") {
            renderHeadless = true;
        } else if (arg == "--hot-reload") {
            hotReloadEnabled = true;
        }
    }
    if (headless) hotReloadEnabled = false;

    InputScript inputScript;
    InputPlayer inputPlayer;
    bool hasInputs = false;
    if (inputsPath.length > 0) {
        auto st = loadInputScript(inputsPath, inputScript);
        if (!st.ok) {
            err("Player: failed to load input script %s:%u: %s", inputsPath, st.errorLine, st.message());
            return;
        }
        hasInputs = true;
    }

    info("Player: launching scene %s (headless=%s)", scenePath, headless ? "true" : "false");

    GameConfig cfg;
    cfg.title = "Game Player";
    cfg.headless = headless;
    cfg.enableGpu = !headless || renderHeadless;
    cfg.enablePhysics = true;
    cfg.enableWater = cfg.enableGpu;
    cfg.hotReload = hotReloadEnabled;
    cfg.rngSeed = rngSeed;
    if (exists(scenePath))
        cfg.initialScene = scenePath;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();

    if (headless && !renderHeadless) {
        info("Player: running %u headless frames...", headlessFrames);
        ulong gcBefore = 0;
        if (assertNoGc) {
            GC.collect();
            gcBefore = GC.stats().allocatedInCurrentThread;
        }

        foreach (frameIdx; 0 .. headlessFrames) {
            if (hasInputs) {
                game.input.beginFrame();
                inputPlayer.applyFrame(frameIdx, game.input, inputScript);
            }
            game.stepFixed(1.0f / 60.0f);
        }

        if (assertNoGc) {
            immutable ulong delta = GC.stats().allocatedInCurrentThread - gcBefore;
            writefln("GC allocations over %u frames in Standalone Player: %u bytes", headlessFrames, delta);
            assert(delta == 0, "GC allocations detected in standalone player frame loop!");
        }

        info("Player: headless test completed successfully!");
        return;
    }

    if (renderHeadless) {
        enum WARMUP = 5;
        foreach (_; 0 .. WARMUP)
            game.stepFrame(1.0f / 60.0f);

        ulong gcBefore = 0;
        if (assertNoGc) {
            GC.collect();
            gcBefore = GC.stats().allocatedInCurrentThread;
        }

        foreach (frameIdx; 0 .. headlessFrames) {
            game.stepFrame(1.0f / 60.0f, (ref GameApp g, float dt) {
                if (hasInputs)
                    inputPlayer.applyFrame(frameIdx, g.input, inputScript);
            });
        }

        if (assertNoGc) {
            immutable delta = GC.stats().allocatedInCurrentThread - gcBefore;
            writefln("GC allocations over %u rendered frames in Standalone Player: %u bytes (%u models loaded)",
                     headlessFrames, delta, game.renderer.loadedAssetCount());
            assert(delta == 0, "GC allocations detected in standalone player render loop!");
        }

        info("Player: rendered headless test completed successfully!");
        return;
    }

    game.run();
    info("Player: exited cleanly.");
}
