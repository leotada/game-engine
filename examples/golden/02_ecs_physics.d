/// Golden Example 02: Custom `@component` POD struct + fixed-step gameplay system + physics bounce.
module golden_02_ecs_physics;

import engine.core.pod : isPod;
import engine.reflect.attrs : component, export_;
import engine.runtime;

@safe:

@component struct BounceTracker {
    @export_ uint bounces = 0;
    float prevY = 0.0f;
    float prevDy = 0.0f;
    bool initialized = false;
}
static assert(isPod!BounceTracker);

void bounceSystem(ref SceneWorld world) {
    foreach (id; world.query!(Transform, BounceTracker)()) {
        auto tr = world.getPtr!Transform(id);
        auto bt = world.getPtr!BounceTracker(id);
        if (!bt.initialized) {
            bt.prevY = tr.position.y;
            bt.initialized = true;
            continue;
        }
        immutable dy = tr.position.y - bt.prevY;
        if (bt.prevDy < -0.001f && dy > 0.001f) bt.bounces++;
        bt.prevDy = dy;
        bt.prevY = tr.position.y;
    }
}

void main(string[] args) {
    bool headless = false;
    foreach (a; args) if (a == "--headless-check") headless = true;

    GameConfig cfg;
    cfg.title = "Golden 02: ECS + Physics";
    cfg.headless = headless;
    cfg.enableGpu = !headless;
    cfg.enablePhysics = true;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();
    game.world.ensureRegistered!BounceTracker();

    auto b = worldBuilder(game.world);
    b.spawn("floor").at(0, -0.5f, 0).cube(10, 1, 10)
        .materialPreset("concrete").staticBox(restitution: 0.8f);

    immutable ball = b.spawn("ball").at(0, 3.0f, 0).sphere(0.45f)
        .materialPreset("gold_polished")
        .dynamicSphere(mass: 1.0f, restitution: 0.85f)
        .withComponent(BounceTracker.init)
        .id();

    b.spawnCamera("cam").at(0, 2.5f, 7.5f).lookAt(0, 1.0f, 0).fovDeg(55).current();
    b.spawnDirLight("sun").direction(0.3f, 1.0f, 0.4f).intensity(3.0f).shadows(true);

    if (headless) {
        foreach (_; 0 .. 120) {
            game.stepFixed(1.0f / 60.0f);
            bounceSystem(game.world);
        }
        assert(game.world.get!BounceTracker(ball).bounces >= 1);
        return;
    }
    game.run((ref GameApp g, float dt) {}, (ref GameApp g, float dt) { bounceSystem(g.world); });
}
