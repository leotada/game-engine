/// Core material decals, cutout, trail, UV transform, and parallax checks.
module demo.render_checks.decals_core;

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
import demo.render_checks.decals_objects;
import demo.render_checks.decals_surfaces;

@safe:

/// area of 2048 overlapping marks and a stack seen from above. Only with `--bench`.
void benchDecals(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem, proceduralDecalLayers;
    import engine.math.vec : Vec2;
    import std.math : PI, sin;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    MaterialParams mp;
    mp.baseColor = [0.35f, 0.35f, 0.35f];
    mp.specularRoughness = 0.8f;
    auto road = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) road.destroy();
    road.renderState = RenderState(BlendMode.opaque);
    ubyte[][4] a, n;
    proceduralDecalLayers(128, a, n);
    const(ubyte)[][4] av = a, nv = n;
    enum CAP = 2048;
    auto decals = DecalSystem.create(CAP);
    auto dr = DecalRenderer.create(app.gpu, scene, av[], nv[], 128, CAP);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    void trails(uint count, uint lanes, float halfWidth) {
        foreach (i; 0 .. count) {
            immutable lane = i % lanes, step = i / lanes;
            immutable z = 14.0f - step * (40.0f / (count / lanes));
            immutable x = -halfWidth + 2 * halfWidth * (lane + 0.5f) / lanes + 0.25f * sin(z * 0.4f + lane);
            decals.spawn(Vec3(x, 0, z), Vec3(0, 1, 0), Vec2(0.28f, 1.15f), 0.3f, PI * 0.5f, 0);
        }
    }
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.3f, 400.0f);
    // Fixed load that decals do not touch: keeps the GPU clock steady between scenes.
    app.renderer.volumetrics().enabled = true;
    scope(exit) app.renderer.volumetrics().enabled = false;
    LightList lights;
    scope(exit) lights.release();
    void frame(ref FrameContext f) {
        lights.clear();
        lights.dirEnabled = true;
        lights.dir.direction = Vec3(0.3f, 1, 0.2f).normalized();
        lights.dir.castShadows = true;
        foreach (i; 0 .. 16) {
            GpuPointLight pl;
            pl.position = Vec3(i % 2 ? 7 : -7, 4, 12.0f - (i / 2) * 6);
            pl.range = 10;
            lights.addPoint(pl);
        }
        dr.update(decals, cam);
        scene.begin(cam);
        scene.draw(quad, road, Vec3(0, 0, 0), Vec3(200, 1, 200));
        scene.renderShadows(f, lights);
        scene.end(f);
    }
    static immutable string[] zones = ["gpu.frame", "gpu.scene.opaque", "gpu.decals", "gpu.clusterCull", "decals."];
    uint shot;
    void run(string label) {
        import std.conv : text;
        timeZones(app, label, zones, (ref FrameContext f) { frame(f); });
        capture(app, text("bench", shot++), (ref FrameContext f) { frame(f); });
    }
    cam.lookAt(Vec3(0, 1.8f, 18), Vec3(0, 0.4f, -2));
    run("decals: none");
    trails(240, 4, 3.0f);
    foreach (i; 0 .. 80)
        decals.spawn(Vec3((i % 10) * 0.7f - 3, 0, 12.0f - (i / 10) * 2.5f), Vec3(0, 1, 0), Vec2(0.12f, 0.12f), 0.1f, i * 0.7f, 1);
    run("decals: street (320)");
    decals.clear();
    trails(CAP, 24, 5.0f);
    run("decals: burnout (2048)");
    decals.clear();
    foreach (i; 0 .. 128)
        decals.spawn(Vec3((i % 4) * 0.1f - 0.15f, 0, (i / 4 % 4) * 0.1f - 0.15f), Vec3(0, 1, 0), Vec2(3, 3), 0.3f, i * 0.4f, 2);
    cam.up = Vec3(0, 0, -1);
    cam.lookAt(Vec3(0, 5, 0), Vec3(0, 0, 0));
    run("decals: stack of 128 from above");
    // Same stack, every decal with parallax (the mud layer has a height field).
    decals.clear();
    DecalStyle deep;
    deep.depthScale = 0.05f;
    foreach (i; 0 .. 128)
        decals.spawn(Vec3((i % 4) * 0.1f - 0.15f, 0, (i / 4 % 4) * 0.1f - 0.15f), Vec3(0, 1, 0), Vec2(3, 3), 0.3f,
                     i * 0.4f, 2, deep);
    run("decals: stack of 128 with parallax");
}

/// Decals reach every lit surface: opaque, SSR, static buffers and glass.
bool checkDecals(ref App app) {
    if (bench) {
        benchDecals(app);
        return true;
    }
    bool ok = checkDecalSurfaces(app);
    ok &= checkDecalMaterials(app);
    ok &= checkDecalOcclusion(app);
    ok &= checkDecalTerrain(app);
    ok &= checkObjectDecals(app);
    ok &= checkDecalNormalFrame(app);
    ok &= checkDecalParallax(app);
    ok &= checkDecalUvTransform(app);
    ok &= checkDecalTrail(app);
    ok &= checkDecalCutout(app);
    return ok;
}

/// Cutout: a hole decal on an opaque plane shows the blue floor below through
/// its core and still paints its dark rim; without `cutout` the core is paint.
/// On glass the same hole opens the pane.
bool checkDecalCutout(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    Material make(float[3] color, uint flags = 0, float transmission = 0) {
        MaterialParams mp;
        mp.baseColor = color;
        mp.specularRoughness = 0.6f;
        mp.flags = flags;
        mp.transmissionWeight = transmission;
        return Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    }
    auto floorMat = make([0.05f, 0.1f, 0.9f]), panel = make([0.6f, 0.6f, 0.6f]);
    auto glass = make([0.9f, 0.9f, 0.9f], MaterialFlags.ssr, 0.9f);
    glass.renderState = RenderState(BlendMode.alpha, true);
    scope(exit) { floorMat.destroy(); panel.destroy(); glass.destroy(); }

    // A hole: opaque core (alpha 1) inside a soot rim (alpha 0.6), clear outside.
    enum uint N = 64;
    auto alb = new ubyte[N * N * 4], nrm = new ubyte[N * N * 4];
    foreach (y; 0 .. N)
        foreach (x; 0 .. N) {
            immutable i = (y * N + x) * 4;
            immutable dx = (x + 0.5f) / N - 0.5f, dy = (y + 0.5f) / N - 0.5f;
            immutable r = dx * dx + dy * dy;
            immutable ubyte a = r < 0.15f * 0.15f ? 255 : (r < 0.35f * 0.35f ? 153 : 0);
            alb[i .. i + 4] = [20, 18, 16, a];
            nrm[i .. i + 4] = [128, 128, 255, 255];
        }
    const(ubyte)[][1] albs = [alb], nrms = [nrm];
    auto decals = DecalSystem.create(8);
    auto dr = DecalRenderer.create(app.gpu, scene, albs[], nrms[], N, 8);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, floorMat, Vec3(0, -1, 0), Vec3(14, 1, 10));
            scene.draw(quad, panel, Vec3(-2, 0, 0), Vec3(3, 1, 3));
            scene.draw(quad, glass, Vec3(2, 0, 0), Vec3(3, 1, 3));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    void place(float cutout) {
        decals.clear();
        DecalStyle st;
        st.normalStrength = 0;
        st.wetness = 0;
        st.cutout = cutout;
        decals.spawn(Vec3(-2, 0, 0), Vec3(0, 1, 0), Vec2(2, 2), 0.4f, 0, 0, st);
        decals.spawn(Vec3(2, 0, 0), Vec3(0, 1, 0), Vec2(2, 2), 0.4f, 0, 0, st);
    }
    place(0);
    auto painted = shoot("decal_cutout_off");
    place(0.9f);
    auto holed = shoot("decal_cutout_on");
    if (!painted.valid || !holed.valid) return expect(false, "cutout captured");

    // Blue over red+green: the floor shows.
    static int blueness(ref const Shot s, uint[2] p) { return s.at(p[0], p[1], 2) - (s.at(p[0], p[1], 0) + s.at(p[0], p[1], 1)) / 2; }
    bool ok = true;
    foreach (k, x; [-2.0f, 2.0f]) {
        immutable core = decalPixel(x, 0, 0), rim = decalPixel(x + 0.5f, 0, 0);
        immutable what = k == 0 ? "opaque panel" : "glass";
        writefln("    %s: core blueness %s painted / %s cut; rim luma %.0f painted / %.0f cut", what,
                 blueness(painted, core), blueness(holed, core), painted.luma(rim[0], rim[1]), holed.luma(rim[0], rim[1]));
        ok &= expect(blueness(holed, core) > 60 && blueness(painted, core) < 20,
                     what ~ ": the cutout core shows the floor behind");
        ok &= expect(abs(holed.luma(rim[0], rim[1]) - painted.luma(rim[0], rim[1])) <= 3,
                     what ~ ": the rim under the threshold still paints");
    }
    return ok;
}

/// `DecalTrail`: a straight trail of ten segments looks like one long decal
/// (the texture runs on), and a half-transparent trail around a curve covers
/// every point once (a gap would show the floor, an overlap a darker joint).
bool checkDecalTrail(ref App app) {
    import std.math : cos, PI, sin;
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem, DecalTrail;
    import engine.math.vec : Vec2;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    MaterialParams mp;
    mp.baseColor = [0.8f, 0.8f, 0.8f];
    mp.specularRoughness = 0.6f;
    auto floorMat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) floorMat.destroy();

    // Layer 0: red follows a cosine of v (seamless when it repeats), green
    // marks one side. Layer 1: black at half coverage.
    enum uint N = 64;
    ubyte[][2] alb = [new ubyte[N * N * 4], new ubyte[N * N * 4]];
    auto nrm = new ubyte[N * N * 4];
    foreach (y; 0 .. N)
        foreach (x; 0 .. N) {
            import std.math : cosF = cos;
            immutable i = (y * N + x) * 4;
            immutable r = cast(ubyte)(128 + 110 * cosF(2 * PI * (y + 0.5f) / N));
            alb[0][i .. i + 4] = [r, x < N / 4 ? 200 : 0, 60, 255];
            alb[1][i .. i + 4] = [0, 0, 0, 128];
            nrm[i .. i + 4] = [128, 128, 255, 255];
        }
    const(ubyte)[][2] albs = [alb[0], alb[1]], nrms = [nrm, nrm];
    auto decals = DecalSystem.create(64);
    auto dr = DecalRenderer.create(app.gpu, scene, albs[], nrms[], N, 64);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, floorMat, Vec3(0, 0, 0), Vec3(14, 1, 10));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    immutable up = Vec3(0, 1, 0);
    DecalStyle st;
    st.normalStrength = 0;
    st.wetness = 0;
    bool ok = true;

    // Straight, along +X from -3 to 3: ten segments vs one decal.
    enum float W = 0.8f, T = 1.7f;
    DecalTrail trail;
    trail.width = W;
    trail.tileLength = T;
    trail.minSegment = 0.5f;
    trail.style = st;
    foreach (k; 0 .. 11) trail.add(decals, Vec3(-3 + k * 0.6f, 0, 0), up);
    auto segments = shoot("decal_trail_straight");
    decals.clear();
    DecalStyle one = st;
    one.edgeFade = Vec2(0.08f, 0);
    one.uvScale = Vec2(1, 6 / T);
    one.uvOffset = Vec2(0, -6 / T);
    decals.spawnAligned(Vec3(0, 0, 0), up, Vec3(1, 0, 0), Vec2(W, 6), 0.3f, 0, one);
    auto single = shoot("decal_trail_single");
    if (!segments.valid || !single.valid) return expect(false, "trail captured");
    int worst = 0;
    foreach (k; 0 .. 10) {
        foreach (x; [-3 + k * 0.6f + 0.02f, -3 + k * 0.6f + 0.3f]) {
            immutable px = decalPixel(x, 0, 0);
            immutable d = windowDiff(segments, single, px[0], px[1]);
            if (d > worst) worst = d;
        }
    }
    immutable mid = decalPixel(0, 0, 0);
    writefln("    straight trail vs one decal: max %s at joints and mid-segments (red %s)", worst,
             segments.at(mid[0], mid[1], 0));
    ok &= expect(worst <= 3, "trail segments continue the texture like one decal");

    // Curve: a half circle of radius 3 in 12 segments, half-transparent black.
    decals.clear();
    DecalStyle half = st;
    trail.end();
    trail.style = half;
    trail.layer = 1;
    trail.minSegment = 0.1f;
    enum uint SEG = 12;
    Vec3 at(float t) { return Vec3(3 * cos(PI * t), 0, 3 * sin(PI * t) - 1.0f); }
    foreach (k; 0 .. SEG + 1) trail.add(decals, at(cast(float) k / SEG), up);
    auto curve = shoot("decal_trail_curve");
    if (!curve.valid) return expect(false, "trail curve captured");
    // Luma at joints and mid-segments, on the centre line and near both edges.
    float lo = 255, hi = 0;
    foreach (k; 1 .. SEG * 2) {
        immutable t = cast(float) k / (SEG * 2);
        immutable p = at(t);
        immutable radial = Vec3(p.x, 0, p.z + 1.0f).normalized();
        foreach (off; [-0.35f * W, 0.0f, 0.35f * W]) {
            immutable q = p + radial * off;
            immutable px = decalPixel(q.x, 0, q.z);
            immutable l = curve.luma(px[0], px[1]);
            lo = l < lo ? l : lo;
            hi = l > hi ? l : hi;
        }
    }
    immutable floorPx = decalPixel(0, 0, -1.0f);
    writefln("    curved half-alpha trail: luma %.1f..%.1f over joints and edges (floor %.1f)", lo, hi,
             curve.luma(floorPx[0], floorPx[1]));
    ok &= expect(hi - lo <= 4 && hi < curve.luma(floorPx[0], floorPx[1]) - 30,
                 "curved trail: no gap and no double cover at the joints");
    return ok;
}

/// UV transform: two decals meeting edge to edge, each showing half of a
/// gradient (`uvScale` 0.5, `uvOffset` 0 and 0.5, no edge fade between them),
/// look like one decal twice as wide. `spawnAligned` keeps the texture upright.
bool checkDecalUvTransform(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    MaterialParams mp;
    mp.baseColor = [0.5f, 0.5f, 0.5f];
    mp.specularRoughness = 0.6f;
    auto floorMat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) floorMat.destroy();

    // Red rises along u, blue falls; green marks the top rows (v < 0.25).
    enum uint N = 64;
    auto alb = new ubyte[N * N * 4], nrm = new ubyte[N * N * 4];
    foreach (y; 0 .. N)
        foreach (x; 0 .. N) {
            immutable i = (y * N + x) * 4;
            immutable r = cast(ubyte)((x * 255 + N / 2) / (N - 1));
            alb[i .. i + 4] = [r, y < N / 4 ? 200 : 0, cast(ubyte)(255 - r), 255];
            nrm[i .. i + 4] = [128, 128, 255, 255];
        }
    const(ubyte)[][1] albs = [alb], nrms = [nrm];
    auto decals = DecalSystem.create(4);
    auto dr = DecalRenderer.create(app.gpu, scene, albs[], nrms[], N, 4);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();
    DecalStyle st;
    st.normalStrength = 0;
    st.wetness = 0;
    st.edgeFade = Vec2(0, 0.08f);
    // Local +Y along world -Z: the top of the screen under the top-down camera.
    immutable fwd = Vec3(0, 0, -1), up = Vec3(0, 1, 0);

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, floorMat, Vec3(0, 0, 0), Vec3(12, 1, 8));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    decals.spawnAligned(Vec3(0, 0, 0), up, fwd, Vec2(4, 2), 0.4f, 0, st);
    auto whole = shoot("decal_uv_whole");
    decals.clear();
    st.uvScale = Vec2(0.5f, 1);
    decals.spawnAligned(Vec3(-1, 0, 0), up, fwd, Vec2(2, 2), 0.4f, 0, st);
    st.uvOffset = Vec2(0.5f, 0);
    decals.spawnAligned(Vec3(1, 0, 0), up, fwd, Vec2(2, 2), 0.4f, 0, st);
    auto halves = shoot("decal_uv_halves");
    if (!whole.valid || !halves.valid) return expect(false, "uv transform captured");

    bool ok = true;
    immutable left = decalPixel(-1.5f, 0, 0), right = decalPixel(1.5f, 0, 0);
    immutable top = decalPixel(0, 0, -0.85f), bottom = decalPixel(0, 0, 0.85f);
    writefln("    whole: red %s left / %s right; green %s top / %s bottom", whole.at(left[0], left[1], 0),
             whole.at(right[0], right[1], 0), whole.at(top[0], top[1], 1), whole.at(bottom[0], bottom[1], 1));
    ok &= expect(whole.at(right[0], right[1], 0) > whole.at(left[0], left[1], 0) + 60, "u runs along the decal X");
    ok &= expect(whole.at(top[0], top[1], 1) > whole.at(bottom[0], bottom[1], 1) + 60,
                 "spawnAligned: the texture top faces `forward`");
    int worst = 0;
    foreach (x; [-1.5f, -0.6f, -0.2f, 0.0f, 0.2f, 0.6f, 1.5f]) {
        immutable px = decalPixel(x, 0, 0.3f);
        immutable d = windowDiff(whole, halves, px[0], px[1]);
        if (d > worst) worst = d;
    }
    writefln("    two halves vs one decal: max %s over the seam and both sides", worst);
    ok &= expect(worst <= 3, "uvScale / uvOffset continue a pattern across decals");
    return ok;
}

/// Parallax occlusion mapping: a decal whose height field is all at the bottom
/// shows its texture shifted towards the eye by `depth · tan(view angle)`, and
/// not at all head-on.
bool checkDecalParallax(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2, Vec4;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    MaterialParams mp;
    mp.baseColor = [0.5f, 0.5f, 0.5f];
    mp.specularRoughness = 0.6f;
    auto floorMat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) floorMat.destroy();

    // Red where u < 0.5 (world -Z: the decal's X is +Z), green beyond; flat,
    // with the whole height field at the bottom (alpha 0).
    enum uint N = 64;
    auto alb = new ubyte[N * N * 4], nrm = new ubyte[N * N * 4];
    foreach (y; 0 .. N)
        foreach (x; 0 .. N) {
            immutable i = (y * N + x) * 4;
            alb[i .. i + 4] = x < N / 2 ? [255, 0, 0, 255] : [0, 255, 0, 255];
            nrm[i .. i + 4] = [128, 128, 255, 0];
        }
    const(ubyte)[][1] albs = [alb], nrms = [nrm];
    auto decals = DecalSystem.create(4);
    auto dr = DecalRenderer.create(app.gpu, scene, albs[], nrms[], N, 4);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();
    enum float depth = 0.3f;
    void place(float depthScale) {
        decals.clear();
        DecalStyle st;
        st.normalStrength = 0;
        st.wetness = 0;
        st.depthScale = depthScale;
        decals.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(3, 3), 0.4f, 0, 0, st);
    }

    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name, ref Camera cam) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, floorMat, Vec3(0, 0, 0), Vec3(6, 1, 6));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    // First row of the centre column, from the top, where green wins over red.
    static int boundary(const Shot s) {
        bool seenRed;
        foreach (y; 0 .. s.h) {
            immutable r = s.at(s.w / 2, y, 0), g = s.at(s.w / 2, y, 1);
            if (r > g + 30) seenRed = true;
            else if (seenRed && g > r + 30) return cast(int) y;
        }
        return -1;
    }
    float pixelY(ref Camera cam, Vec3 p) {
        immutable c = cam.viewProjection() * Vec4(p.x, p.y, p.z, 1);
        return (1 - c.y / c.w) * 0.5f * WIN_H;
    }

    bool ok = true;
    Camera top = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    top.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    top.up = Vec3(0, 0, -1);
    Camera side = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    side.lookAt(Vec3(0, 5, 8), Vec3(0, 0, 0));
    foreach (k, cam; [top, side]) {
        place(0);
        immutable flat = boundary(shoot(k ? "decal_parallax_side_off" : "decal_parallax_top_off", cam));
        place(depth);
        immutable deep = boundary(shoot(k ? "decal_parallax_side_on" : "decal_parallax_top_on", cam));
        if (flat < 0 || deep < 0) {
            ok &= expect(false, "parallax boundary found");
            continue;
        }
        if (k == 0) {
            writefln("    head-on: boundary row %s without parallax, %s with", flat, deep);
            ok &= expect(abs(deep - flat) <= 1, "parallax does not shift a decal seen head-on");
        } else {
            // The floor point seen at the boundary lies `depth · horizontal / vertical`
            // further from the eye: the boundary shows that much closer.
            immutable shift = depth * 8.0f / 5.0f;
            immutable want = pixelY(cam, Vec3(0, 0, shift)) - pixelY(cam, Vec3(0, 0, 0));
            writefln("    oblique: boundary row %s without parallax, %s with (%.1f px expected)", flat, deep, want);
            ok &= expect(abs((deep - flat) - want) <= 0.25f * want + 1, "parallax shifts towards the eye by depth · tan");
        }
    }
    return ok;
}

