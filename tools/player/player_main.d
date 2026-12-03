/// Standalone game player entrypoint built on `engine.runtime.GameApp` (zero editor dependencies).
module tools.player.player_main;

import core.memory : GC;
import std.file : exists;
import std.stdio : writefln;

import engine.core.log : info;
import engine.runtime;

version (Symgc_cards) {
    /// Default runtime options when built with Symgc configurations: activate steadygc concurrent collector.
    extern (C) __gshared string[] rt_options = ["gcopt=gc:sdcq"];
}

@safe:

void main(string[] args) {
    string scenePath = "assets/scenes/arena_01.scene.json";
    bool headless = false;
    uint headlessFrames = 0;
    bool assertNoGc = false;
    bool renderHeadless = false;
    bool hotReloadEnabled = false;

    foreach (arg; args[1 .. $]) {
        if (arg.length > 8 && arg[0 .. 8] == "--scene=") {
            scenePath = arg[8 .. $];
        } else if (arg.length > 18 && arg[0 .. 18] == "--headless-frames=") {
            import std.conv : to;
            headless = true;
            headlessFrames = arg[18 .. $].to!uint();
        } else if (arg == "--assert-no-gc") {
            assertNoGc = true;
        } else if (arg == "--render") {
            renderHeadless = true;
        } else if (arg == "--hot-reload") {
            hotReloadEnabled = true;
        }
    }
    if (headless) hotReloadEnabled = false;

    info("Player: launching scene %s (headless=%s)", scenePath, headless ? "true" : "false");

    GameConfig cfg;
    cfg.title = "Game Player";
    cfg.headless = headless;
    cfg.enableGpu = !headless || renderHeadless;
    cfg.enablePhysics = true;
    cfg.enableWater = cfg.enableGpu;
    cfg.hotReload = hotReloadEnabled;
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

        foreach (_; 0 .. headlessFrames)
            game.stepFixed(1.0f / 60.0f);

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

        foreach (_; 0 .. headlessFrames)
            game.stepFrame(1.0f / 60.0f);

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
