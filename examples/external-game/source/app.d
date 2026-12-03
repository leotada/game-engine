/// Minimal external game project depending on `dawnforge` via `engine.runtime`.
module app;

import engine.runtime;

@safe:

void main(string[] args) {
    bool headless = false;
    foreach (arg; args) {
        if (arg == "--headless-check") headless = true;
    }

    GameConfig cfg;
    cfg.title = "External Game Example";
    cfg.headless = headless;
    cfg.enableGpu = !headless;
    cfg.enablePhysics = true;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();

    auto b = worldBuilder(game.world);
    b.spawn("floor")
        .at(0, -0.5f, 0)
        .cube(10, 0.5f, 10)
        .materialColor(0.35f, 0.37f, 0.40f, roughness: 0.85f)
        .staticBox();

    immutable hero = b.spawn("hero")
        .at(0, 2.0f, 0)
        .rotDeg(0, 45, 0)
        .sphere(0.5f)
        .materialPreset("brushed_steel")
        .dynamicSphere(mass: 1.5f)
        .id();

    b.spawnCamera("main_cam")
        .at(0, 4, 9)
        .lookAt(0, 0.5f, 0)
        .fovDeg(55)
        .current();

    b.spawnDirLight("sun")
        .direction(0.4f, 1.0f, 0.3f)
        .intensity(2.5f)
        .shadows(true);

    if (headless) {
        foreach (_; 0 .. 30) game.stepFixed(1.0f / 60.0f);
        assert(game.world.get!Transform(hero).position.y < 2.0f);
        return;
    }

    game.run();
}
