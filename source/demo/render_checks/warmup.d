/// Pipeline warmup render check.
module demo.render_checks.warmup;

import std.math : abs;
import std.stdio : writefln, writeln;

import bindings.wgpu : WGPUTextureFormat;
import engine.app;
import engine.gpu.gtao : AoQuality, AoSettings;
import engine.gpu.pipeline : BlendMode, RenderState;
import engine.gpu.post : AaMode, OutputTransfer, PostPassDesc, PostSettings, PostStage;
import engine.gpu.renderer : FrameContext;
import engine.gpu.skinned : SkinnedMesh;
import engine.graphics.material : Material, MaterialFlags, MaterialParams;
import engine.graphics.texmesh : TexMesh;
import engine.graphics.texture : alphaCoverageOf, Sampler, Texture, TextureDesc, TextureFilter, TextureWrap;
import engine.graphics.types : Color4, SkinnedVertex, TexTanVert, TexVert;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.camera : Camera;
import engine.scene.light : GpuPointLight, GpuSpotLight, LightList;
import engine.scene.pipeline_warmup : PipelineCreateInfo;
import engine.scene.scene3d_textured : Scene3DTextured;
import engine.scene.static_instances : StaticBuildOptions, StaticInstanceBuffer, StaticInstanceDesc;
import demo.render_checks.harness;

@safe:


private __gshared uint gOnDemandPipelinesShared;

/// Pipelines the scene reported built outside a warmup since the last reset.
private ref uint gOnDemandPipelines() @trusted nothrow @nogc { return gOnDemandPipelinesShared; }

private void countOnDemand(ref const PipelineCreateInfo info) nothrow @nogc @trusted {
    if (info.onDemand) gOnDemandPipelinesShared++;
}

/// `PipelineWarmup`: after warming a scene that uses every lazy pipeline path (decals,
/// GTAO with SSR materials, volumetric light, SMAA + sharpening, terrain, CPU and GPU
/// static buffers, surface-shader displacement, masked, skinned, transmissive, soft,
/// alpha and additive particles, shadows), drawing it builds no pipeline.
bool checkPipelineWarmup(ref App app) {
    import engine.gpu.frame_stats : gpuFrameStats;
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2;
    import engine.scene.pipeline_warmup : PipelineWarmup;
    import engine.terrain.heightmap : Heightmap, TerrainDesc;
    import engine.terrain.material : TerrainLayer, TerrainMaterial;
    import engine.terrain.renderer : TerrainRenderer, TerrainRenderSettings;
    import engine.terrain.splat : MAX_TERRAIN_LAYERS, SplatMap;
    import engine.terrain.terrain : Terrain;

    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    scene.onPipelineCreated = &countOnDemand;
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto px = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 256) {
        px[i * 4 .. i * 4 + 4] = 255;
        if ((i / 4 + i / 64) % 2) px[i * 4 + 3] = 0;
    }
    auto holes = Texture.fromPixels(app.gpu, px, 16, 16);
    scope(exit) holes.destroy();

    // Renderer settings of a "high" preset.
    auto post = neutralPost();
    post.aaMode = AaMode.smaa;
    post.sharpness = 0.3f;
    post.autoExposure.enabled = true;
    app.renderer.postSettings() = post;
    app.renderer.ambientOcclusion().enabled = true;
    app.renderer.volumetrics().enabled = true;
    scope(exit) {
        app.renderer.ambientOcclusion().enabled = false;
        app.renderer.volumetrics().enabled = false;
        app.renderer.postSettings() = neutralPost();
    }

    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto tan = TexMesh.sphere(app.gpu, 16, 8, true);
    scope(exit) tan.destroy();

    immutable shader = scene.createSurfaceShader(`
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
fn displaceEx(d: DisplaceIn) -> vec3<f32> { return d.localPos + vec3<f32>(0.1 * d.localPos.y, 0.0, 0.0); }
`);
    if (shader == 0) return expect(false, "surface shader compiles");
    Material make(float[3] color, RenderState st, uint flags = 0, bool mask = false, uint sh = 0,
                  float transmission = 0) {
        MaterialParams mp;
        mp.baseColor = color;
        mp.flags = flags;
        mp.transmissionWeight = transmission;
        auto m = Material.create(app.gpu, scene.materialLayout(), sampler, mask ? holes : white, mp,
                                 null, null, null, null);
        m.renderState = st;
        m.surfaceShader = sh;
        m.displacementBound = sh ? 0.3f : 0;
        return m;
    }
    auto opaque = make([0.7f, 0.2f, 0.2f], RenderState(BlendMode.opaque, true));
    scope(exit) opaque.destroy();
    auto leaves = make([0.2f, 0.7f, 0.2f], RenderState(BlendMode.opaque, true, true, true), 0, true);
    scope(exit) leaves.destroy();
    auto displaced = make([0.2f, 0.3f, 0.8f], RenderState(BlendMode.opaque, true), 0, false, shader);
    scope(exit) displaced.destroy();
    auto plain = make([0.5f, 0.5f, 0.5f], RenderState.init);
    scope(exit) plain.destroy();
    auto mirror = make([0.8f, 0.8f, 0.8f], RenderState(BlendMode.opaque, true), MaterialFlags.ssr);
    scope(exit) mirror.destroy();
    auto glass = make([0.9f, 0.9f, 0.9f], RenderState(BlendMode.alpha, true), 0, false, 0, 0.8f);
    scope(exit) glass.destroy();
    auto smoke = make([0.4f, 0.4f, 0.4f], RenderState(BlendMode.alpha, false), MaterialFlags.soft);
    scope(exit) smoke.destroy();
    auto spark = make([1.0f, 0.6f, 0.2f], RenderState(BlendMode.additive, false));
    scope(exit) spark.destroy();

    // Static buffers, on the CPU and GPU culling paths.
    auto meshes = new TexMesh*[3];
    auto mats = new Material*[4];
    () @trusted {
        meshes[0] = &cube; meshes[1] = &quad; meshes[2] = &tan;
        mats[0] = &opaque; mats[1] = &leaves; mats[2] = &displaced; mats[3] = &plain;
    }();
    auto descs = new StaticInstanceDesc[48];
    foreach (i, ref d; descs) {
        d.mesh = cast(uint) (i % 3);
        d.material = cast(uint) (i % 4);
        d.model = Mat4.translation(-12 + (i % 8) * 3.0f, 1, -6 - (i / 8) * 3.0f);
    }
    StaticInstanceBuffer build(bool gpu) {
        StaticBuildOptions o;
        o.cellSize = 16;
        o.gpuCull = gpu;
        return StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
    }
    auto cpuStatic = build(false);
    scope(exit) cpuStatic.destroy();
    auto gpuStatic = build(true);
    scope(exit) gpuStatic.destroy();

    // Skinned quad.
    auto sv = new SkinnedVertex[4];
    foreach (i, ref v; sv) {
        immutable float u = (i == 1 || i == 2) ? 1 : 0, w = i >= 2 ? 1 : 0;
        v.position = [u - 0.5f, 0, w - 0.5f];
        v.normal = [0, 1, 0];
        v.uv = [u, w];
        v.tangent = [1, 0, 0, 1];
        v.joints = [0, 0, 0, 0];
        v.weights = [1, 0, 0, 0];
    }
    auto skinned = SkinnedMesh.fromData(app.gpu, sv, [0u, 2, 1, 0, 3, 2]);
    scope(exit) skinned.destroy();
    immutable Mat4[1] palette = [Mat4.identity()];

    // Terrain under everything.
    TerrainDesc td;
    td.chunkCells = 64;
    td.samplesX = td.samplesZ = 65;
    td.cellSize = 0.75f;
    td.origin = Vec3(-24, 0, -40);
    td.minHeight = 0;
    td.maxHeight = 4;
    auto splat = SplatMap.create(16, 16);
    foreach (i; 0 .. 16 * 16) splat.weights[i * MAX_TERRAIN_LAYERS] = 255;
    auto terrain = Terrain.create(Heightmap.create(td), splat);
    auto grey = new ubyte[16 * 16 * 4], flat = new ubyte[16 * 16 * 4], orm = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        grey[i * 4 .. i * 4 + 4] = [128, 128, 128, 128];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
        orm[i * 4 .. i * 4 + 4] = [255, 128, 0, 255];
    }
    TerrainLayer[1] layers;
    const(ubyte)[][1] greyL = [grey], flatL = [flat], ormL = [orm];
    auto terrainMat = TerrainMaterial.create(app.gpu, layers[], greyL[], flatL[], ormL[], 16);
    scope(exit) terrainMat.destroy();
    auto ground = TerrainRenderer.create(app.gpu, scene, terrain, terrainMat, TerrainRenderSettings.init);
    scope(exit) ground.destroy();
    () @trusted { ground.attach(scene, terrain); }();
    scope(exit) ground.detach();

    // Decals attached: every lit depth-writing material leaves the default pipelines.
    const(ubyte)[][1] alb = [grey], nrm = [flat];
    auto decals = DecalSystem.create(8);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 8);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();
    DecalStyle style;
    decals.spawn(Vec3(0, 0.5f, -8), Vec3(0, 1, 0), Vec2(2, 2), 0.4f, 0, 0, style);

    LightList lights;
    scope(exit) lights.release();
    float t = 0;
    void drawScene(ref FrameContext f) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.3f, 200.0f);
        immutable eye = Vec3(-6 + 8 * t, 6, 10);
        cam.lookAt(eye, Vec3(0, 0, -10));
        lights.clear();
        lights.dirEnabled = true;
        lights.dir.direction = Vec3(0.4f, 1, 0.3f).normalized();
        lights.dir.intensity = 3;
        lights.dir.castShadows = true;
        lights.dir.cascades.count = 2;
        lights.dir.cascades.maxDistance = 60;
        dr.update(decals, cam);
        scene.begin(cam);
        ground.update(terrain, cam);
        scene.submitStatic(cpuStatic);
        if (gpuStatic.gpuCulled) scene.submitStatic(gpuStatic);
        scene.draw(cube, mirror, Vec3(4, 1, -2), Vec3(1, 1, 1));
        scene.draw(tan, glass, Vec3(-4, 1.5f, -2), Vec3(1, 1, 1));
        scene.draw(quad, smoke, Vec3(0, 2, -4), Vec3(2, 1, 2));
        scene.draw(quad, spark, Vec3(2, 2.5f, -4), Vec3(1, 1, 1));
        scene.drawSkinned(skinned, leaves, Mat4.translation(-2, 2, 0), Color4.white, palette[]);
        scene.drawSkinned(skinned, opaque, Mat4.translation(2, 2, 0), Color4.white, palette[]);
        scene.renderShadows(f, lights);
        scene.end(f);
    }
    bool frame(scope void delegate(ref FrameContext) @safe body_) {
        app.pollEvents();
        auto f = app.beginFrame(Color4(0, 0, 0, 1));
        if (!f.valid) return false;
        body_(f);
        app.resolvePost(f);
        app.endFrame(f);
        return true;
    }

    // Loading screen: warm up, one step per frame, then one more frame to flush the counters.
    PipelineWarmup warm;
    warm.begin(scene, app.renderer);
    warm.add(scene, cpuStatic);
    warm.add(scene, gpuStatic);
    warm.add(scene, cube, mirror);
    warm.add(scene, tan, glass);
    warm.add(scene, quad, smoke);
    warm.add(scene, quad, spark);
    warm.addSkinned(scene, skinned, leaves);
    warm.addSkinned(scene, skinned, opaque);
    warm.addTerrain(ground);
    warm.addEffects(app.renderer);
    immutable queued = warm.total;
    uint loadingFrames = 0;
    float lastProgress = -1;
    bool monotonic = true;
    while (!warm.step(scene, app.renderer, 0)) {
        if (warm.progress < lastProgress) monotonic = false;
        lastProgress = warm.progress;
        if (!frame((ref FrameContext f) {})) return expect(false, "loading frame");
        loadingFrames++;
    }
    if (!frame((ref FrameContext f) {})) return expect(false, "loading frame");
    writefln("    warmup: %s steps over %s loading frames", queued, loadingFrames + 1);

    uint playFrames() {
        gOnDemandPipelines = 0;
        uint n = 0;
        foreach (i; 0 .. 90) {
            t = i / 90.0f;
            if (!frame(&drawScene)) return uint.max;
            n += gpuFrameStats().pipelinesCreated;
        }
        return n;
    }
    immutable created = playFrames();
    writefln("    after warmup: %s pipelines created, %s reported on demand", created, gOnDemandPipelines);
    bool ok = expect(queued > 10, "warmup queued the scene's variants");
    ok &= expect(monotonic && warm.progress == 1, "progress rises to 1");
    ok &= expect(loadingFrames + 1 >= queued, "a zero budget still advances one step per call");
    ok &= expect(gOnDemandPipelines == 0, "no scene pipeline built on demand");
    ok &= expect(created == 0, "gpu.count.pipelinesCreated stays 0");

    // Running the same warmup again queues nothing.
    warm.begin(scene, app.renderer);
    warm.add(scene, cpuStatic);
    warm.add(scene, gpuStatic);
    warm.add(scene, cube, mirror);
    warm.addSkinned(scene, skinned, leaves);
    warm.addTerrain(ground);
    warm.addEffects(app.renderer);
    ok &= expect(warm.total == 0, "a second warmup has nothing to build");

    // The player changes the graphics options: only the new variants are built.
    app.renderer.postSettings().aaMode = AaMode.cmaa2;
    app.renderer.ambientOcclusion().treatDefaultBlendAsOpaque = true;
    scope(exit) app.renderer.ambientOcclusion().treatDefaultBlendAsOpaque = false;
    warm.begin(scene, app.renderer);
    warm.add(scene, cpuStatic);
    warm.add(scene, gpuStatic);
    warm.add(scene, cube, mirror);
    warm.add(scene, tan, glass);
    warm.add(scene, quad, smoke);
    warm.add(scene, quad, spark);
    warm.addSkinned(scene, skinned, leaves);
    warm.addSkinned(scene, skinned, opaque);
    warm.addTerrain(ground);
    warm.addEffects(app.renderer);
    immutable requeued = warm.total;
    warm.finish(scene, app.renderer);
    if (!frame((ref FrameContext f) {})) return expect(false, "loading frame");
    immutable createdAfterChange = playFrames();
    writefln("    options changed: %s steps, then %s pipelines created", requeued, createdAfterChange);
    ok &= expect(requeued > 0 && requeued < queued, "an options change queues only the new variants");
    ok &= expect(createdAfterChange == 0 && gOnDemandPipelines == 0, "no pipeline built after the second warmup");

    // Without a warmup the hitch is reported: a new material state.
    auto late = make([0.3f, 0.3f, 0.9f], RenderState(BlendMode.additive, true));
    scope(exit) late.destroy();
    gOnDemandPipelines = 0;
    frame((ref FrameContext f) {
        auto cam = Camera.create(0.9f, WIN_W, WIN_H, 0.3f, 200.0f);
        scene.begin(cam);
        scene.draw(tan, late, Vec3(0, 1, -5), Vec3(1, 1, 1));
        scene.end(f);
    });
    ok &= expect(gOnDemandPipelines == 1 && scene.stats.pipelinesOnDemand == 1,
                 "a draw that builds a pipeline is reported once");
    return ok;
}
