/// Extended `GameApp` deterministic replay unit tests.
module engine.runtime.game_app_tests;

@safe:

@("gameApp: CPU headless worldBuilder + stepFixed + stepFrame simulation")
@safe unittest {
    import engine.runtime.builder : worldBuilder;
    import engine.runtime.game_app : GameApp, GameConfig;
    import engine.scene.graph : Transform;

    GameConfig cfg;
    cfg.title = "Headless Test";
    cfg.headless = true;
    cfg.enableGpu = false;
    cfg.enablePhysics = true;

    auto game = GameApp.create(cfg);
    scope (exit) game.destroy();

    assert(!game.hasGpu());
    assert(game.hasPhysics());
    assert(game.running());

    auto b = worldBuilder(game.world);
    b.spawn("floor")
        .at(0, -0.5f, 0)
        .cube(10, 0.5f, 10)
        .staticBox();

    immutable hero = b.spawn("hero")
        .at(0, 2.0f, 0)
        .sphere(0.5f)
        .dynamicSphere(1.5f)
        .id();

    foreach (_; 0 .. 20)
        game.stepFixed(1.0f / 60.0f);

    assert(game.world.get!Transform(hero).position.y < 2.0f);

    // stepFrame + close() in headless callback mode
    int ticks = 0;
    game.run((ref GameApp g, float dt) {
        ticks++;
        if (ticks >= 5) g.close();
    });
    assert(ticks == 5);
    assert(!game.running());
}

@("gameApp: deterministic headless replay with seed + InputScript")
@safe unittest {
    import box3d_import : b3BodyId;
    import engine.math.vec : Vec3;
    import engine.physics.body : applyLinearImpulseToCenter, isBodyValid;
    import engine.platform.input : InputState, Key;
    import engine.platform.input_script : InputPlayer, InputScript, parseInputScript;
    import engine.runtime.builder : worldBuilder;
    import engine.runtime.game_app : GameApp, GameConfig;
    import engine.scene.graph : Transform;

    Transform runSim(ulong seed, ref const InputScript script) {
        GameConfig cfg;
        cfg.headless = true;
        cfg.enableGpu = false;
        cfg.enablePhysics = true;
        cfg.rngSeed = seed;

        auto game = GameApp.create(cfg);
        scope (exit) game.destroy();

        auto b = worldBuilder(game.world);
        b.spawn("floor").at(0, -0.5f, 0).cube(20, 0.5f, 20).staticBox();
        immutable hero = b.spawn("hero").at(0, 2.0f, 0).sphere(0.5f).dynamicSphere(1.0f).id();
        game.syncPhysics();

        b3BodyId heroBody;
        foreach (i, eid; game.sim.bodyEntities) {
            if (eid == hero) {
                heroBody = game.sim.bodies[i];
                break;
            }
        }
        assert(isBodyValid(heroBody));

        InputState inp;
        InputPlayer player;

        foreach (frameIdx; 0 .. 45u) {
            inp.beginFrame();
            player.applyFrame(frameIdx, inp, script);
            if (inp.keyDown(Key.w)) {
                immutable float jitter = game.rng.range(-0.1f, 0.1f);
                applyLinearImpulseToCenter(heroBody, Vec3(jitter, 0.0f, -0.25f));
            }
            if (inp.keyPressed(Key.space)) {
                applyLinearImpulseToCenter(heroBody, Vec3(0.0f, 2.5f, 0.0f));
            }
            game.stepFixed(1.0f / 60.0f);
        }

        return game.world.get!Transform(hero);
    }

    InputScript script;
    auto st = parseInputScript(
        "0 key_down w\n" ~
        "10 key_press space\n" ~
        "20 mouse_delta 15 -5\n" ~
        "30 key_up w\n",
        script,
    );
    assert(st.ok);

    immutable t1 = runSim(1337, script);
    immutable t2 = runSim(1337, script);
    immutable t3 = runSim(9999, script);

    assert(t1.position == t2.position);
    assert(t1.rotation == t2.rotation);
    assert(t1.scale == t2.scale);
    assert(t1.position != t3.position);
}
