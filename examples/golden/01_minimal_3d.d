/// Golden Example 01: Minimal code-first 3D scene with `GameApp`, `worldBuilder`,
/// lighting presets, and OpenPBR material presets.
module golden_01_minimal_3d;

import engine.runtime;

@safe:

void main(string[] args) {
    bool headless = false;
    foreach (a; args) if (a == "--headless-check") headless = true;

    GameConfig cfg;
    cfg.title = "Golden 01: Minimal 3D";
    cfg.headless = headless;
    cfg.enableGpu = !headless;
    cfg.enablePhysics = true;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();
    assert(game.applyLightingPreset("golden_hour"));

    auto b = worldBuilder(game.world);
    b.spawn("floor").at(0, -0.5f, 0).cube(12, 1, 12)
        .materialPreset("concrete").staticBox();

    immutable orb = b.spawn("orb").at(0, 2.5f, 0).sphere(0.5f)
        .materialPreset("brushed_steel").dynamicSphere(mass: 1.5f).id();

    b.spawn("pedestal").at(2.2f, 0.5f, 0).beveledBox(1.0f, 1.0f, 1.0f, bevel: 0.05f)
        .materialPreset("wood_oak").staticBox();

    b.spawnCamera("cam").at(0, 3.5f, 8.0f).lookAt(0, 0.8f, 0).fovDeg(55).current();
    b.spawnDirLight("sun").direction(0.4f, 1.0f, 0.3f).intensity(2.8f).shadows(true);

    if (headless) {
        foreach (_; 0 .. 30) game.stepFixed(1.0f / 60.0f);
        assert(game.world.get!Transform(orb).position.y < 2.5f);
        return;
    }
    game.run();
}
