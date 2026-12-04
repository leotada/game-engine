/// High-level canonical runtime application (`GameApp` & `GameConfig`).
///
/// Wraps `App` (when GPU is enabled), `SceneWorld`, `PhysicsWorld`,
/// `PhysicsSimSession`, `SceneRenderer`, `SceneLightSettings`, `WorldStreamer`,
/// `GameClock`, `AssetHotReloader`, and `TunableRegistry` into a single
/// ergonomic lifecycle supporting both interactive windowed games and
/// CPU-only headless simulation (`enableGpu = false`).
module engine.runtime.game_app;

import core.time : MonoTime;
import std.file : exists;

import engine.app : App;
import engine.core.clock : GameClock;
import engine.core.gc : gcReclaimToOs;
import engine.core.log : err, info, warn;
import engine.core.rng : Rng;
import engine.ecs.scene_world : SceneWorld;
import engine.ecs.store : EntityId, noEntity;
import engine.graphics.types : Color4;
import engine.hotreload.asset_reload : AssetHotReloader, HotReloadTargets, batchContains;
import engine.hotreload.tunables : TunableRegistry;
import engine.math.vec : Vec3;
import engine.physics.world : PhysicsWorld;
import engine.platform.input : InputState, Key;
import engine.reflect.descriptor : ComponentTypeId, invalidComponentTypeId;
import engine.runtime.components :
    Camera3D, MaterialOverride, MeshLod, Name, Parent, PhysicsBody,
    ReflectionProbe, SourceOrigin, Visual;
import engine.runtime.lighting : applyPresetToSettings = applyLightingPreset, SceneLightSettings;
import engine.runtime.physics_sim : PhysicsSimSession, makeAssetResolver;
import engine.runtime.scene_load : SceneLoadOptions, loadSceneGravity, loadSceneIntoWorld;
import engine.runtime.scene_renderer : SceneRenderer, findCurrentCamera, sceneCameraToGpu;
import engine.scene.camera : Camera;
import engine.scene.graph : Transform;
import engine.scene.light : Light;
import engine.scene.lighting_presets : LightingPreset;
import engine.scene.prefab : PrefabInstance;
import engine.scene.scene_file : loadSceneFileWithSpans, validateScene;
import engine.scene.streamer : WorldStreamer;
import engine.water.component : WaterSurface;

version (NoLiveIpc) {
    private enum bool GAMEAPP_LIVE_IPC = false;
} else version (StaticSDLDeps) {
    private enum bool GAMEAPP_LIVE_IPC = false;
} else {
    import engine.devtools.live_ipc : LIVE_IPC_ENABLED;
    private enum bool GAMEAPP_LIVE_IPC = LIVE_IPC_ENABLED;
    static if (LIVE_IPC_ENABLED) {
        import engine.devtools.live_ipc : LiveIpcServer, pollGameAppIpc;
    }
}

@safe:

/// Startup configuration for `GameApp.create`.
struct GameConfig {
    string title = "Dawnforge Game";
    uint width = 1280;
    uint height = 720;
    bool headless = false;       /// true = no SDL window (uses headless GpuContext in AI-3)
    bool enableGpu = true;       /// false = pure CPU/physics headless simulation
    bool enablePhysics = true;
    bool enableWater = false;
    bool hotReload = false;
    float fixedDt = 1.0f / 60.0f;
    ulong rngSeed = 0x9E37_79B9_7F4A_7C15UL;
    string initialScene;         /// optional *.dfscene (AI-2) or legacy *.scene.json
    string ipcPath;              /// optional AF_UNIX socket path for `df live` (dev builds only)
}

/// High-level code-first runtime application. Move-only; call `destroy()` or let RAII clean up.
struct GameApp {
    SceneWorld world;
    PhysicsWorld physics;
    PhysicsSimSession sim;
    SceneLightSettings lights;
    WorldStreamer streamer;
    GameClock clock;
    App app;
    SceneRenderer renderer;
    AssetHotReloader hotReload;
    TunableRegistry tunables;

    float[3] gravity = [0.0f, -9.81f, 0.0f];
    Color4 clearColor = Color4(0.08f, 0.09f, 0.12f, 1.0f);
    ulong rngSeed = 0x9E37_79B9_7F4A_7C15UL;
    Rng rng;
    bool closeOnEscape = true;
    bool simPaused = false;
    uint pendingStepCount = 0;
    uint frameCounter = 0;
    double simTimeSec = 0.0;
    double lastFrameMs = 0.0;

    private void* _liveIpcPtr = null;

    private bool _enableGpu = true;
    private bool _enablePhysics = true;
    private bool _enableWater = false;
    private bool _waterAttached = false;
    private bool _headless = false;
    private bool _hotReloadEnabled = false;
    private bool _streamingEnabled = false;
    private bool _gpuInitialized = false;
    private bool _physicsInitialized = false;
    private bool _running = true;
    private bool _destroyed = false;
    private ComponentTypeId _physicsBodyTypeId = invalidComponentTypeId;
    private uint _knownPhysicsCount = uint.max;
    private Vec3 _lastCameraPos = Vec3(0.0f, 0.0f, 0.0f);
    private char[512] _scenePathBuf = 0;
    private size_t _scenePathLen = 0;

    @disable this(this);

    ~this() {
        destroy();
    }

    /// Create and initialize a `GameApp` from `cfg`.
    static GameApp create(GameConfig cfg) @trusted {
        GameApp g;
        g._enableGpu = cfg.enableGpu;
        g._enablePhysics = cfg.enablePhysics;
        g._enableWater = cfg.enableWater;
        g._headless = cfg.headless;
        g._hotReloadEnabled = cfg.hotReload && !cfg.headless && cfg.enableGpu;
        g.rngSeed = cfg.rngSeed;
        g.rng = Rng.fromSeed(cfg.rngSeed);

        immutable float hz = cfg.fixedDt > 0.0f ? (1.0f / cfg.fixedDt) : 60.0f;
        g.clock = GameClock.create(hz, 5);

        // Register all built-in runtime components upfront so frame-loop queries stay @nogc.
        g.world.ensureRegistered!Transform();
        g.world.ensureRegistered!Name();
        g.world.ensureRegistered!Parent();
        g.world.ensureRegistered!Visual();
        g.world.ensureRegistered!MaterialOverride();
        g.world.ensureRegistered!Light();
        g._physicsBodyTypeId = g.world.ensureRegistered!PhysicsBody();
        g.world.ensureRegistered!Camera3D();
        g.world.ensureRegistered!MeshLod();
        g.world.ensureRegistered!ReflectionProbe();
        g.world.ensureRegistered!SourceOrigin();
        g.world.ensureRegistered!WaterSurface();
        g.world.ensureRegistered!PrefabInstance();

        if (cfg.initialScene.length > 0) {
            g.loadScene(cfg.initialScene);
        }

        if (g._enablePhysics) {
            g.physics = PhysicsWorld.createDefault();
            g.physics.setGravity(Vec3(g.gravity[0], g.gravity[1], g.gravity[2]));
            g._physicsInitialized = true;
            g.sim.beginSimulate(g.world, g.physics, makeAssetResolver(g.world));
            g.updateKnownPhysicsCount();
        }

        if (g._enableGpu) {
            if (cfg.headless)
                g.app = App.createHeadless(cfg.width, cfg.height);
            else
                g.app = App.create(cfg.title, cfg.width, cfg.height);
            g.renderer = SceneRenderer.create(g.app.gpu);
            g._gpuInitialized = true;
            if (g.lights.hasLightingPreset) {
                immutable cc = g.lights.activeLightingPreset.clearColor;
                g.clearColor = Color4(cc[0], cc[1], cc[2], cc[3]);
                g.renderer.syncLighting(g.app.gpu, g.lights);
            }
            g.renderer.syncAssets(g.app.gpu, g.world);

            if (g._hotReloadEnabled) {
                g.tunables.addFilesUnder("assets");
                g.renderer.enableDependencyTracking();
                if (!g.hotReload.init(["assets"]))
                    g._hotReloadEnabled = false;
            }
        }

        if (cfg.ipcPath.length > 0) {
            g.enableLiveIpc(cfg.ipcPath);
        }

        return g;
    }

    bool hasGpu() const nothrow @nogc { return _gpuInitialized; }
    bool hasPhysics() const nothrow @nogc { return _physicsInitialized; }
    bool running() const nothrow @nogc { return _running; }
    bool isStreaming() const nothrow @nogc { return _streamingEnabled; }

    bool hasLiveIpc() const nothrow @nogc @trusted {
        static if (GAMEAPP_LIVE_IPC)
            return _liveIpcPtr !is null && (cast(const(LiveIpcServer)*) _liveIpcPtr).active();
        else
            return false;
    }

    bool enableLiveIpc(scope const(char)[] path) @trusted {
        static if (GAMEAPP_LIVE_IPC) {
            if (_liveIpcPtr is null)
                _liveIpcPtr = new LiveIpcServer();
            auto srv = cast(LiveIpcServer*) _liveIpcPtr;
            if (!srv.open(path)) {
                _liveIpcPtr = null;
                return false;
            }
            return true;
        } else {
            return false;
        }
    }

    void close() nothrow @nogc {
        _running = false;
        if (_gpuInitialized)
            app.close();
    }

    /// Input state (only valid when `hasGpu()` is true).
    ref InputState input() return nothrow @nogc {
        return app.input;
    }

    /// Currently loaded scene path, if any.
    const(char)[] scenePath() const return nothrow @nogc {
        return _scenePathBuf[0 .. _scenePathLen];
    }

    /// Load a scene file into `world`, updating gravity, streaming, physics bodies, and GPU assets.
    void loadScene(string path) @trusted {
        if (_streamingEnabled) {
            streamer.stopWorker();
            _streamingEnabled = false;
        }
        if (_physicsInitialized && sim.active) {
            sim.stopSimulate(world);
        }

        auto parsed = loadSceneFileWithSpans(path);
        if (!parsed.ok) {
            import std.conv : to;
            auto first = parsed.parseErrors[0];
            immutable loc = first.span.valid()
                ? (first.span.line.to!string ~ ":" ~ first.span.col.to!string ~ ": ")
                : "";
            throw new Exception(path ~ ":" ~ loc ~ first.message);
        }
        auto sf = parsed.scene;
        loadSceneIntoWorld(world, sf, lights, SceneLoadOptions.init, &parsed.spans);
        gravity = loadSceneGravity(sf);
        setScenePath(path);

        if (sf.hasChunkManifest && sf.chunkManifest.chunks.length > 0) {
            streamer.initFromManifest(sf.chunkManifest);
            streamer.startWorker();
            _streamingEnabled = true;
        }

        if (_physicsInitialized && physics.valid()) {
            physics.setGravity(Vec3(gravity[0], gravity[1], gravity[2]));
            sim.beginSimulate(world, physics, makeAssetResolver(world));
            updateKnownPhysicsCount();
        }

        if (lights.hasLightingPreset) {
            immutable cc = lights.activeLightingPreset.clearColor;
            clearColor = Color4(cc[0], cc[1], cc[2], cc[3]);
        }

        if (_gpuInitialized) {
            if (lights.hasLightingPreset) renderer.syncLighting(app.gpu, lights);
            renderer.syncAssets(app.gpu, world);
        }
        gcReclaimToOs();
        info("GameApp: loaded scene %s (%d entities)", path, cast(int) world.entityCount());
    }

    /// Synchronize any newly spawned `PhysicsBody` entities (e.g. from `WorldBuilder`) into Box3D.
    void syncPhysics() @trusted {
        if (!_physicsInitialized || !physics.valid())
            return;
        sim.syncNewBodies(world, physics, makeAssetResolver(world));
        updateKnownPhysicsCount();
    }

    /// Apply a named lighting preset (`day_clear`, `golden_hour`, `overcast`, `night_moon`, `studio_neutral`).
    bool applyLightingPreset(scope const(char)[] name) @trusted {
        if (!applyPresetToSettings(lights, name))
            return false;
        immutable cc = lights.activeLightingPreset.clearColor;
        clearColor = Color4(cc[0], cc[1], cc[2], cc[3]);
        if (_gpuInitialized)
            renderer.syncLighting(app.gpu, lights);
        return true;
    }

    /// Apply an explicit `LightingPreset` in one call.
    void applyLightingPreset(ref const LightingPreset preset, scope const(char)[] name = "") @trusted {
        applyPresetToSettings(lights, preset, name);
        immutable cc = lights.activeLightingPreset.clearColor;
        clearColor = Color4(cc[0], cc[1], cc[2], cc[3]);
        if (_gpuInitialized)
            renderer.syncLighting(app.gpu, lights);
    }

    /// Deterministic single fixed simulation step (streaming + physics).
    void stepFixed(float dt) {
        syncPhysicsIfNeeded();
        if (_streamingEnabled)
            streamer.update(world, _lastCameraPos, 2.0f);
        if (_physicsInitialized && physics.valid() && sim.active)
            sim.tick(world, physics, dt);
    }

    /// Advance one frame: poll OS events, run fixed steps, invoke update callback, and render if GPU is active.
    void stepFrame(
        float dt,
        scope void delegate(ref GameApp, float) onUpdate = null,
        scope void delegate(ref GameApp, float) onFixedUpdate = null,
        scope void delegate(ref GameApp) onPreStep = null
    ) @trusted {
        if (_destroyed || !_running)
            return;

        immutable t0 = MonoTime.currTime;

        if (_gpuInitialized) {
            ensureWaterAttached();
            app.pollEvents();
            app.handleResize();
            if (closeOnEscape && app.input.keyPressed(Key.escape)) {
                close();
                return;
            }
            if (!app.running()) {
                _running = false;
                return;
            }
            if (_hotReloadEnabled)
                pollHotReload(dt);
        }

        static if (GAMEAPP_LIVE_IPC) {
            if (_liveIpcPtr !is null) {
                pollGameAppIpc(*cast(LiveIpcServer*) _liveIpcPtr, this);
                if (!_running)
                    return;
            }
        }

        if (onPreStep !is null)
            onPreStep(this);

        if (simPaused) {
            if (pendingStepCount > 0) {
                immutable uint count = pendingStepCount;
                pendingStepCount = 0;
                immutable float fdt = clock.fixedDt;
                foreach (_; 0 .. count) {
                    stepFixed(fdt);
                    if (onFixedUpdate !is null)
                        onFixedUpdate(this, fdt);
                    frameCounter++;
                    simTimeSec += fdt;
                }
            } else if (_headless) {
                bool needRender = false;
                static if (GAMEAPP_LIVE_IPC) {
                    if (_liveIpcPtr !is null)
                        needRender = (cast(LiveIpcServer*) _liveIpcPtr).needsRenderThisFrame();
                }
                if (!needRender) {
                    static if (GAMEAPP_LIVE_IPC) {
                        if (_liveIpcPtr !is null && (cast(LiveIpcServer*) _liveIpcPtr).active())
                            (cast(LiveIpcServer*) _liveIpcPtr).waitForEvent(16);
                    }
                    lastFrameMs = cast(double) (MonoTime.currTime - t0).total!"usecs" / 1000.0;
                    return;
                }
            }
        } else {
            immutable step = clock.advance(dt);
            foreach (_; 0 .. step.steps) {
                stepFixed(step.fixedDt);
                if (onFixedUpdate !is null)
                    onFixedUpdate(this, step.fixedDt);
                frameCounter++;
                simTimeSec += step.fixedDt;
            }

            if (onUpdate !is null)
                onUpdate(this, step.scaledDt);
        }

        if (!_running)
            return;

        if (!_gpuInitialized) {
            lastFrameMs = cast(double) (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            static if (GAMEAPP_LIVE_IPC) {
                if (_liveIpcPtr !is null && (cast(LiveIpcServer*) _liveIpcPtr).active())
                    (cast(LiveIpcServer*) _liveIpcPtr).onFrameEnd(this);
            }
            return;
        }

        immutable uint winW = viewportWidth();
        immutable uint winH = viewportHeight();
        immutable Camera viewCam = activeCamera(winW, winH);
        _lastCameraPos = viewCam.position;

        static if (GAMEAPP_LIVE_IPC) {
            if (_liveIpcPtr !is null) {
                auto srv = cast(LiveIpcServer*) _liveIpcPtr;
                if (srv.active() && srv.wantsCapture()) {
                    app.requestCapture();
                    srv.markCaptureArmed();
                }
            }
        }

        auto frame = app.beginFrame(clearColor);
        if (!frame.valid)
            return;

        frame.setViewport(0.0f, 0.0f, cast(float) winW, cast(float) winH, winW, winH);
        renderer.render(app.gpu, world, frame, viewCam, lights, cast(float) winH);

        app.pumpEvents();
        app.resolvePost(frame);
        if (!frame.valid) {
            if (frame.acquireNeedsRecover())
                app.recoverSurface();
            return;
        }
        app.endFrame(frame);

        lastFrameMs = cast(double) (MonoTime.currTime - t0).total!"usecs" / 1000.0;
        static if (GAMEAPP_LIVE_IPC) {
            if (_liveIpcPtr !is null && (cast(LiveIpcServer*) _liveIpcPtr).active())
                (cast(LiveIpcServer*) _liveIpcPtr).onFrameEnd(this);
        }
    }

    /// Run the main loop until `close()` / window quit / Esc.
    void run(
        scope void delegate(ref GameApp, float) onFixedUpdate = null,
        scope void delegate(ref GameApp, float) onUpdate = null
    ) @trusted {
        if (_destroyed)
            return;

        if (_gpuInitialized) {
            ensureWaterAttached();
            app.run((float dt) {
                stepFrame(dt, onUpdate, onFixedUpdate);
            });
            return;
        }

        // Headless CPU mode: only loop when user callbacks or live IPC can drive exit via `close()`.
        if (onFixedUpdate is null && onUpdate is null && !hasLiveIpc())
            return;
        while (_running && !_destroyed) {
            stepFrame(clock.fixedDt, onUpdate, onFixedUpdate);
        }
    }

    /// Release all owned resources in safe dependency order. Idempotent.
    void destroy() @trusted {
        if (_destroyed)
            return;
        _destroyed = true;
        _running = false;

        static if (GAMEAPP_LIVE_IPC) {
            if (_liveIpcPtr !is null) {
                (cast(LiveIpcServer*) _liveIpcPtr).close();
                _liveIpcPtr = null;
            }
        }

        if (_streamingEnabled) {
            streamer.stopWorker();
            streamer.destroyAll();
            _streamingEnabled = false;
        }
        if (_hotReloadEnabled) {
            hotReload.shutdown();
            _hotReloadEnabled = false;
        }
        if (_physicsInitialized) {
            if (sim.active)
                sim.stopSimulate(world);
            _physicsInitialized = false;
        }
        if (_gpuInitialized) {
            renderer.destroy();
            app.destroy();
            _gpuInitialized = false;
        }
    }

    // -----------------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------------

    private void ensureWaterAttached() @trusted {
        if (_enableWater && !_waterAttached && _gpuInitialized) {
            renderer.enableWater(app.gpu, app.renderer);
            _waterAttached = true;
        }
    }

    private void syncPhysicsIfNeeded() nothrow @trusted {
        if (!_physicsInitialized || !physics.valid())
            return;
        auto store = world.getStore(_physicsBodyTypeId);
        immutable uint count = store !is null ? store.count : 0;
        if (!sim.active || count != _knownPhysicsCount) {
            try {
                sim.syncNewBodies(world, physics, makeAssetResolver(world));
            } catch (Exception) {}
            _knownPhysicsCount = count;
        }
    }

    private void updateKnownPhysicsCount() nothrow @nogc @trusted {
        auto store = world.getStore(_physicsBodyTypeId);
        _knownPhysicsCount = store !is null ? store.count : 0;
    }

    /// Active viewport width (headless target or window drawable width; 1280 fallback).
    uint viewportWidth() const nothrow @nogc {
        if (!_gpuInitialized) return 1280;
        return app.gpu.isHeadless()
            ? (app.gpu.width() > 0 ? app.gpu.width() : 1280)
            : (app.window.width > 0 ? app.window.width : 1280);
    }

    /// Active viewport height (headless target or window drawable height; 720 fallback).
    uint viewportHeight() const nothrow @nogc {
        if (!_gpuInitialized) return 720;
        return app.gpu.isHeadless()
            ? (app.gpu.height() > 0 ? app.gpu.height() : 720)
            : (app.window.height > 0 ? app.window.height : 720);
    }

    /// Resolve the active scene `Camera3D`, or the default fallback overview camera.
    Camera activeCamera(uint winW, uint winH) {
        immutable EntityId camEntity = findCurrentCamera(world);
        if (camEntity != noEntity)
            return sceneCameraToGpu(world, camEntity, cast(float) winW, cast(float) winH);

        immutable float aspect = winH > 0 ? cast(float) winW / cast(float) winH : 16.0f / 9.0f;
        auto cam = Camera.create(0.9f, aspect, 0.1f, 1000.0f);
        cam.lookAt(Vec3(0.0f, 4.0f, 9.0f), Vec3(0.0f, 0.5f, 0.0f));
        return cam;
    }

    /// Render a single frame from an explicit camera (used by `SimHarness` multi-view capture).
    bool renderView(ref const Camera viewCam, uint winW, uint winH) @trusted {
        if (_destroyed || !_gpuInitialized)
            return false;
        ensureWaterAttached();
        auto frame = app.beginFrame(clearColor);
        if (!frame.valid)
            return false;

        frame.setViewport(0.0f, 0.0f, cast(float) winW, cast(float) winH, winW, winH);
        renderer.render(app.gpu, world, frame, viewCam, lights, cast(float) winH);

        app.resolvePost(frame);
        if (!frame.valid) {
            if (frame.acquireNeedsRecover())
                app.recoverSurface();
            return false;
        }
        app.endFrame(frame);
        return true;
    }

    private Camera resolveActiveCamera(uint winW, uint winH) {
        return activeCamera(winW, winH);
    }

    private void setScenePath(scope const(char)[] path) nothrow @nogc {
        immutable n = path.length < _scenePathBuf.length ? path.length : _scenePathBuf.length;
        if (n > 0)
            _scenePathBuf[0 .. n] = path[0 .. n];
        _scenePathLen = n;
    }

    private void pollHotReload(float dt) @trusted {
        HotReloadTargets t;
        t.gpu = &app.gpu;
        t.renderer = &renderer;
        t.world = &world;
        t.tunables = &tunables;
        immutable before = hotReload.batchCount;
        hotReload.poll(dt, t);
        if (hotReload.batchCount == before || _scenePathLen == 0)
            return;
        string pathStr = _scenePathBuf[0 .. _scenePathLen].idup;
        if (!batchContains(hotReload.watcher.changedPaths, pathStr))
            return;
        if (_streamingEnabled) {
            warn("GameApp: root scene changed; reload of streamed worlds needs a restart");
            return;
        }
        bool stopped = false;
        try {
            auto parsed = loadSceneFileWithSpans(pathStr);
            if (!parsed.ok) {
                err("GameApp: scene reload failed (keeping running scene): ", parsed.parseErrors[0].message);
                return;
            }
            auto sf = parsed.scene;
            auto check = validateScene(sf, true, &parsed.spans);
            if (!check.ok) {
                err("GameApp: scene reload failed (keeping running scene): ", check.errors[0].message);
                return;
            }
            if (_physicsInitialized && sim.active) {
                sim.stopSimulate(world);
                stopped = true;
            }
            loadSceneIntoWorld(world, sf, lights, SceneLoadOptions.init, &parsed.spans);
            gravity = loadSceneGravity(sf);
            if (_physicsInitialized && physics.valid()) {
                physics.setGravity(Vec3(gravity[0], gravity[1], gravity[2]));
                sim.beginSimulate(world, physics, makeAssetResolver(world));
                updateKnownPhysicsCount();
            }
            renderer.syncAssets(app.gpu, world);
            info("GameApp: hot-reloaded scene ", pathStr);
        } catch (Exception e) {
            if (stopped)
                err("GameApp: scene reload failed (world is empty; fix file to reload): ", e.msg);
            else
                err("GameApp: scene reload failed (keeping running scene): ", e.msg);
        }
    }
}
