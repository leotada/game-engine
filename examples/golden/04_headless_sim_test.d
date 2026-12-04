/// Golden Example 04: Deterministic headless `SimHarness`, `.inputs` replay,
/// zero-GC check, and `WorldOracle` assertions.
module golden_04_headless_sim_test;

import engine.devtools.sim_harness;
import engine.devtools.world_oracle;
import engine.runtime;

@safe:

void main() {
    SimConfig cfg;
    cfg.scenePath = "examples/golden/05_scene.dfscene";
    cfg.headlessGpu = false;
    cfg.enablePhysics = true;
    cfg.assertNoGc = true;
    cfg.seed = 1234;

    auto sim = SimHarness.create(cfg);
    scope (exit) sim.destroy();

    immutable status = sim.feedInputs(
        "0  key_down w\n" ~
        "20 key_up   w\n"
    );
    assert(status.ok);

    EntityId hero = noEntity;
    foreach (id; sim.game.world.query!(Name)()) {
        if (sim.game.world.strings.get(sim.game.world.get!Name(id).id) == "Orb") hero = id;
    }
    assert(hero != noEntity);
    immutable startZ = sim.game.world.get!Transform(hero).position.z;

    sim.beginGcMeasure();
    sim.stepFrames(30, (ref GameApp g, float dt) {
        if (g.input.keyDown(Key.w)) {
            auto tr = g.world.get!Transform(hero);
            tr.position.z -= 3.0f * dt;
            g.world.set(hero, tr);
        }
    });
    sim.pauseGcMeasure();

    auto rep = sim.inspect();
    assert(rep.warnings.length == 0, "expected zero WorldOracle warnings");
    assert(rep.metrics.totalEntities >= 4);
    assert(sim.measuredGcBytes() == 0, "frame loop must allocate 0 GC bytes");
    assert(sim.game.world.get!Transform(hero).position.z < startZ);
}
