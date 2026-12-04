/// Surface and material decal render checks.
module demo.render_checks.decals_surfaces;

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

/// authored with the decal's material, nothing else changes, newest on top.
bool checkDecalSurfaces(ref App app) {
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
    Material make(bool red, uint flags, float transmission = 0, bool depthWrite = true) {
        MaterialParams mp;
        mp.baseColor = red ? [1.0f, 0.0f, 0.0f] : [0.5f, 0.5f, 0.5f];
        mp.specularRoughness = 0.4f;
        mp.flags = flags;
        mp.transmissionWeight = transmission;
        auto m = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
        m.renderState = RenderState(BlendMode.alpha, depthWrite);
        return m;
    }
    enum { opaque, ssr, glass, puddle, floorMat, blocked }
    Material[6][2] mats; // [grey, red]
    foreach (v; 0 .. 2) {
        mats[v][opaque] = make(v == 1, 0);
        mats[v][ssr] = make(v == 1, MaterialFlags.ssr);
        mats[v][glass] = make(v == 1, MaterialFlags.ssr, 0.8f);
        // Same pass as the glass, with no transmission left.
        mats[v][blocked] = make(v == 1, MaterialFlags.ssr | MaterialFlags.transmission);
        // Puddle-like: blended without depth write, receives no decals.
        mats[v][puddle] = make(false, MaterialFlags.ssr, 0, false);
        mats[v][floorMat] = make(false, 0);
    }
    scope(exit) foreach (v; 0 .. 2) foreach (ref m; mats[v]) m.destroy();

    // Tiles seen from above, one per kind of receiver.
    static immutable float[6] xs = [-5, -3, -1, 1, 3, 5];
    static immutable string[6] names = ["opaque", "SSR", "static buffer", "skinned", "glass", "puddle"];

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
    auto si = [0u, 2, 1, 0, 3, 2];
    auto skinned = SkinnedMesh.fromData(app.gpu, sv, si);
    scope(exit) skinned.destroy();
    immutable Mat4[1] palette = [Mat4.identity()];

    StaticInstanceBuffer makeStatic(ref Material m) {
        auto meshes = new TexMesh*[1];
        auto ms = new Material*[1];
        () @trusted { meshes[0] = &quad; ms[0] = &m; }();
        auto descs = new StaticInstanceDesc[1];
        descs[0].model = Mat4.translation(xs[2], 0, 0) * Mat4.scaling(1.8f, 1, 4);
        return StaticInstanceBuffer.build(app.gpu, meshes, ms, descs, StaticBuildOptions.init);
    }
    auto sibGrey = makeStatic(mats[0][ssr]);
    scope(exit) sibGrey.destroy();
    auto sibRed = makeStatic(mats[1][ssr]);
    scope(exit) sibRed.destroy();

    // Layers: red and green, flat normals.
    ubyte[][2] colors = [new ubyte[16 * 16 * 4], new ubyte[16 * 16 * 4]];
    auto flat = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        colors[0][i * 4 .. i * 4 + 4] = [255, 0, 0, 255];
        colors[1][i * 4 .. i * 4 + 4] = [0, 255, 0, 255];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
    }
    const(ubyte)[][2] alb = [colors[0], colors[1]], nrm = [flat, flat];
    auto decals = DecalSystem.create(128);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 128);
    scope(exit) dr.destroy();
    DecalStyle style;
    style.roughness = 0.4f;
    style.normalStrength = 0;
    style.wetness = 0;
    void spawn(float x, float y, uint layer = 0) {
        decals.spawn(Vec3(x, y, 0), Vec3(0, 1, 0), Vec2(1.2f, 1.2f), 0.4f, 0, layer, style);
    }

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    bool secondPane;
    Shot shoot(string name, uint v) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0.2f, 1, 0.1f).normalized();
            lights.dir.intensity = 1.5f;
            lights.dir.castShadows = false;
            GpuPointLight p;
            p.position = Vec3(0, 3, 1);
            p.range = 20;
            p.intensity = 12;
            lights.addPoint(p);
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, mats[v][floorMat], Vec3(0, -1, 0), Vec3(14, 1, 10));
            scene.draw(quad, mats[v][opaque], Vec3(xs[0], 0, 0), Vec3(1.8f, 1, 4));
            scene.draw(quad, mats[v][ssr], Vec3(xs[1], 0, 0), Vec3(1.8f, 1, 4));
            scene.submitStatic(v == 0 ? sibGrey : sibRed);
            scene.drawSkinned(skinned, mats[v][opaque],
                              Mat4.translation(xs[3], 0, 0) * Mat4.scaling(1.8f, 1, 4), Color4.white, palette[]);
            // A decal blocks transmission: the authored pane has none.
            scene.draw(quad, mats[v][v == 0 ? glass : blocked], Vec3(xs[4], 0, 0), Vec3(1.8f, 1, 4));
            scene.draw(quad, mats[v][puddle], Vec3(xs[5], 0, 0), Vec3(1.8f, 1, 4));
            if (secondPane) scene.draw(quad, mats[v][glass], Vec3(xs[4], 1, 0), Vec3(1.8f, 1, 4));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }

    // Detached: today's pipelines.
    auto none = shoot("decals_detached", 0);
    if (!none.valid) return expect(false, "frame captured");
    () @trusted { dr.attach(scene); }();
    auto empty = shoot("decals_empty", 0);
    auto red = shoot("decals_authored", 1);
    // Boxes in view that touch no surface.
    foreach (x; xs) spawn(x, 3);
    auto floating = shoot("decals_floating", 0);
    decals.clear();
    foreach (x; xs) spawn(x, 0);
    auto marked = shoot("decals_marked", 0);

    bool ok = true;
    ok &= expect(pixelsDiffering(none, empty) == 0, "attached with no decal: same image");
    writefln("    boxes touching nothing: %s px differ", pixelsDiffering(none, floating));
    ok &= expect(pixelsDiffering(none, floating) == 0, "boxes touching no surface: same image");
    foreach (i, x; xs) {
        immutable c = decalPixel(x, 0, 0);
        if (i == 5) {
            ok &= expect(windowDiff(none, marked, c[0], c[1]) == 0, "no decal on the puddle-like surface");
            continue;
        }
        immutable r = rednessAt(marked, c[0], c[1]);
        immutable d = windowDiff(marked, red, c[0], c[1]);
        writefln("    %s: redness %s, max %s from the authored surface", names[i], r, d);
        ok &= expect(r > 40, "decal visible on " ~ names[i]);
        ok &= expect(d <= 2, names[i] ~ ": decal equals the authored surface");
    }

    // A second pane over the glass tile: the decal on it shows too.
    secondPane = true;
    spawn(xs[4], 1);
    auto stacked = shoot("decals_stacked_glass", 0);
    immutable top = decalPixel(xs[4], 1, 0);
    ok &= expect(rednessAt(stacked, top[0], top[1]) > 40, "decal visible on the upper of two glass panes");
    secondPane = false;

    // Overlap: the newest wins, across mask words and a wrapped ring, from any view.
    immutable c = decalPixel(xs[0], 0, 0);
    foreach (newest; 0 .. 2) {
        decals.clear();
        foreach (_; 0 .. 150) spawn(xs[0], 0, 1 - newest);
        spawn(xs[0], 0, newest);
        auto a = shoot("decals_order", 0);
        immutable r = rednessAt(a, c[0], c[1]);
        ok &= expect(newest == 0 ? r > 40 : r < -40,
                     newest == 0 ? "newest decal (red) covers the older ones" : "newest decal (green) covers the older ones");
        cam.lookAt(Vec3(0.05f, 10, 0.05f), Vec3(0.05f, 0, 0.05f));
        auto b = shoot("decals_order_moved", 0);
        immutable rb = rednessAt(b, c[0], c[1]);
        ok &= expect(newest == 0 ? rb > 40 : rb < -40, "same order after the camera moves");
        cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    }
    return ok;
}

/// What a decal does to the material: each tile with a decal equals the tile
/// authored with the expected material.
bool checkDecalMaterials(ref App app) {
    import engine.graphics.decals : DecalReceiver, DecalRenderer, DecalStyle, DecalSystem;
    import engine.scene.scene3d_textured : LOD_AUTO;
    import engine.math.vec : Vec2;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto tilted = Texture.solid(app.gpu, 200, 128, 220);
    scope(exit) tilted.destroy();
    app.renderer.postSettings() = neutralPost();

    struct Look {
        bool red;
        float roughness = 0.4f, metalness = 0, coat = 0, transmission = 0;
        bool bumpy, transmissive;
    }
    Material make(Look l, uint receiver = uint.max) {
        MaterialParams mp;
        mp.baseColor = l.red ? [1.0f, 0.0f, 0.0f] : [0.5f, 0.5f, 0.5f];
        mp.specularRoughness = l.roughness;
        mp.baseMetalness = l.metalness;
        mp.coatWeight = l.coat;
        mp.coatRoughness = 0.05f;
        mp.transmissionWeight = l.transmission;
        mp.flags = (l.bumpy ? MaterialFlags.normal : 0) | (l.transmissive ? MaterialFlags.transmission : 0);
        mp.decalChannels = receiver;
        return Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null,
                               l.bumpy ? &tilted : null, null, null);
    }

    struct Case {
        string name;
        Look surface, expected;
        float coatRemoval = 1, transmissionBlock = 1, normalBlend = 0, wetness = 1;
        uint layer = 0;
        float roughness = 0.4f, metallic = 0;
        bool dryExpected;
        uint channels = uint.max, receiver = uint.max;
        /// `DecalReceiver.channels` of the drawn instance.
        uint instanceChannels = uint.max;
        bool shaded; // surface shader material
    }
    Case[7] cases = [
        Case("coat removed", Look(false, 0.4f, 0, 1), Look(true)),
        Case("coat kept", Look(false, 0.4f, 0, 1), Look(true, 0.4f, 0, 1), 0),
        Case("transmission kept", Look(false, 0.4f, 0, 0, 0.8f, false, true),
             Look(true, 0.4f, 0, 0, 0.8f, false, true), 1, 0),
        Case("ORM texels", Look(false, 0.9f), Look(true, 0.4f, 1)),
        Case("normal replaced", Look(false, 0.4f, 0, 0, 0, true), Look(true), 1, 1, 1),
        Case("normal kept", Look(false, 0.4f, 0, 0, 0, true), Look(true, 0.4f, 0, 0, 0, true)),
        Case("surface shader", Look(false), Look(true)),
    ];
    cases[6].shaded = true;
    immutable passThrough = scene.createSurfaceShader(`
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
`);
    if (passThrough == 0) return expect(false, "surface shader compiles");
    // The ORM layer takes the style values times its texels.
    cases[3].layer = 1;
    cases[3].roughness = 1;
    cases[3].metallic = 1;

    Case[6] channelCases = [
        // Skid-like decal (channel 0) on a car-like surface (channel 1): untouched.
        Case("channel excluded", Look(false), Look(false)),
        Case("channel shared", Look(false), Look(true)),
        Case("receives nothing", Look(false), Look(false)),
        // The same on the instance mask (a character drawn without the ground channel).
        Case("instance excluded", Look(false), Look(false)),
        Case("instance shared", Look(false), Look(true)),
        // Material and instance masks are ANDed: each shares a bit with the decal, not with each other.
        Case("instance and material disjoint", Look(false), Look(false)),
    ];
    channelCases[0].channels = 1;
    channelCases[0].receiver = 2;
    channelCases[1].channels = 3;
    channelCases[1].receiver = 2;
    channelCases[2].receiver = 0;
    channelCases[3].channels = 1;
    channelCases[3].instanceChannels = 2;
    channelCases[4].channels = 3;
    channelCases[4].instanceChannels = 2;
    channelCases[5].channels = 3;
    channelCases[5].receiver = 1;
    channelCases[5].instanceChannels = 2;

    Case[2] rainCases = [
        Case("wet like the surface", Look(false), Look(true)),
        Case("ignores rain", Look(false), Look(true)),
    ];
    rainCases[1].wetness = 0;
    rainCases[1].dryExpected = true;

    auto red = new ubyte[16 * 16 * 4], flat = new ubyte[16 * 16 * 4];
    auto ormWhite = new ubyte[16 * 16 * 4], ormMetal = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        red[i * 4 .. i * 4 + 4] = [255, 0, 0, 255];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
        ormWhite[i * 4 .. i * 4 + 4] = [255, 255, 255, 255];
        ormMetal[i * 4 .. i * 4 + 4] = [255, 102, 255, 255]; // roughness 0.4, metal 1
    }
    const(ubyte)[][2] alb = [red, red], nrm = [flat, flat], orm = [ormWhite, ormMetal];
    auto decals = DecalSystem.create(16);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 16, false, orm[]);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    bool run(Case[] set, float wetness) {
        auto before = new Material[set.length];
        auto after = new Material[set.length];
        foreach (i, ref c; set) {
            before[i] = make(c.surface, c.receiver);
            after[i] = make(c.expected);
            if (c.shaded) before[i].surfaceShader = after[i].surfaceShader = passThrough;
        }
        scope(exit) foreach (i; 0 .. set.length) { before[i].destroy(); after[i].destroy(); }
        static float xOf(size_t i) { return -5.4f + 1.8f * cast(float) i; }

        Shot shoot(string name, bool expected) {
            return capture(app, name, (ref FrameContext f) {
                lights.clear();
                lights.dirEnabled = true;
                lights.dir.direction = Vec3(0.1f, 1, 0.1f).normalized();
                lights.dir.intensity = 1.5f;
                lights.dir.castShadows = false;
                GpuPointLight p;
                p.position = Vec3(0, 3, 1);
                p.range = 20;
                p.intensity = 12;
                lights.addPoint(p);
                dr.update(decals, cam);
                scene.setWeather(wetness, 0, 0);
                scene.begin(cam);
                foreach (i, ref c; set) {
                    immutable float shelter = expected && c.dryExpected ? 1 : 0;
                    DecalReceiver receiver;
                    receiver.channels = c.instanceChannels;
                    scene.drawMatrix(quad, expected ? after[i] : before[i],
                                     Mat4.translation(xOf(i), 0, 0) * Mat4.scaling(1.6f, 1, 4),
                                     Color4.white, [1.0f, 0.0f, 0.0f, shelter], LOD_AUTO, receiver);
                }
                scene.renderShadows(f, lights);
                scene.end(f);
            });
        }
        decals.clear();
        auto authored = shoot("decals_material_authored", true);
        foreach (i, ref c; set) {
            DecalStyle st;
            st.roughness = c.roughness;
            st.metallic = c.metallic;
            st.normalStrength = 0;
            st.coatRemoval = c.coatRemoval;
            st.transmissionBlock = c.transmissionBlock;
            st.normalBlend = c.normalBlend;
            st.wetness = c.wetness;
            st.channels = c.channels;
            decals.spawn(Vec3(xOf(i), 0, 0), Vec3(0, 1, 0), Vec2(1.2f, 1.2f), 0.4f, 0, c.layer, st);
        }
        auto marked = shoot("decals_material_marked", false);
        if (!authored.valid || !marked.valid) return expect(false, "frame captured");
        bool ok = true;
        foreach (i, ref c; set) {
            immutable px = decalPixel(xOf(i), 0, 0);
            immutable d = windowDiff(marked, authored, px[0], px[1]);
            writefln("    %s: max %s from the expected surface", c.name, d);
            ok &= expect(d <= 2, "decal material: " ~ c.name);
        }
        return ok;
    }
    bool ok = run(cases[], 0);
    ok &= run(channelCases[], 0);
    ok &= run(rainCases[], 1);
    return ok;
}

/// Object decals: bound to a target, they follow its instances through rigid
/// motion and skinning, paint nothing else, and equal the authored surface.
bool checkObjectDecals(ref App app) {
    import engine.graphics.decals : DecalReceiver, DecalRenderer, DecalStyle, DecalSystem, DecalTarget;
    import engine.math.vec : Vec2, Vec4;
    import engine.scene.scene3d_textured : LOD_AUTO;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    Material make(bool red, uint flags, float transmission = 0) {
        MaterialParams mp;
        mp.baseColor = red ? [1.0f, 0.0f, 0.0f] : [0.5f, 0.5f, 0.5f];
        mp.specularRoughness = 0.4f;
        mp.flags = flags;
        mp.transmissionWeight = transmission;
        return Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    }
    enum { grey, red, glass, blocked }
    Material[4] mats = [make(false, 0), make(true, 0), make(false, MaterialFlags.ssr, 0.8f),
                        make(true, MaterialFlags.ssr | MaterialFlags.transmission)];
    scope(exit) foreach (ref m; mats) m.destroy();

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
    auto si = [0u, 2, 1, 0, 3, 2];
    auto skinned = SkinnedMesh.fromData(app.gpu, sv, si);
    scope(exit) skinned.destroy();

    ubyte[][2] colors = [new ubyte[16 * 16 * 4], new ubyte[16 * 16 * 4]];
    auto flat = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        colors[0][i * 4 .. i * 4 + 4] = [255, 0, 0, 255];
        colors[1][i * 4 .. i * 4 + 4] = [0, 255, 0, 255];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
    }
    const(ubyte)[][2] alb = [colors[0], colors[1]], nrm = [flat, flat];
    auto decals = DecalSystem.create(16, 64, 8);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 16, false, null, 64, 8);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();
    immutable door = decals.createTargets(), body = decals.createTargets(), skin = decals.createTargets(),
              pane = decals.createTargets(), tile = decals.createTargets();
    if (tile.isNull()) return expect(false, "targets allocated");

    // A door next to a body, a skinned quad, a glass pane and an opaque tile, seen from above.
    static Mat4 tilePose(float x, float z, float yaw = 0) {
        return Mat4.translation(x, 0, z) * Mat4.rotationY(yaw) * Mat4.scaling(1.8f, 1, 1.8f);
    }
    immutable doorRest = tilePose(-4, -2), doorMoved = tilePose(-4, 2, 0.6f), bodyPose = tilePose(-2.2f, -2);
    immutable skinPose = tilePose(1, -2), panePose = tilePose(4.5f, -2), opaquePose = tilePose(4.5f, 2);
    immutable Mat4 boneMoved = Mat4.translation(0, 0, 1.2f) * Mat4.rotationY(0.5f);
    bool moved, useTargets = true, authored;
    Mat4[1] palette = [Mat4.identity()];
    static immutable float[4] plain = [1.0f, 0.0f, 0.0f, 0.0f];

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    Shot shoot(string name) {
        return capture(app, name, (ref FrameContext f) {
            DecalReceiver on(DecalTarget t) {
                DecalReceiver r;
                if (useTargets && !authored) r.target = t;
                return r;
            }
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0.2f, 1, 0.1f).normalized();
            lights.dir.intensity = 1.5f;
            lights.dir.castShadows = false;
            GpuPointLight p;
            p.position = Vec3(0, 3, 1);
            p.range = 20;
            p.intensity = 12;
            lights.addPoint(p);
            dr.update(decals, cam);
            scene.begin(cam);
            scene.draw(quad, mats[grey], Vec3(0, -1, 0), Vec3(14, 1, 10));
            scene.drawMatrix(quad, mats[grey], moved ? doorMoved : doorRest, Color4.white, plain, LOD_AUTO, on(door));
            scene.drawMatrix(quad, mats[grey], bodyPose, Color4.white, plain, LOD_AUTO, on(body));
            scene.drawSkinned(skinned, mats[grey], skinPose, Color4.white, palette[], plain, on(skin));
            scene.drawMatrix(quad, mats[authored ? blocked : glass], panePose, Color4.white, plain, LOD_AUTO, on(pane));
            scene.drawMatrix(quad, mats[authored ? red : grey], opaquePose, Color4.white, plain, LOD_AUTO, on(tile));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    static uint[2] pixelOf(Mat4 m, Vec3 local) {
        immutable w = m * Vec4(local.x, local.y, local.z, 1);
        return decalPixel(w.x, w.y, w.z);
    }

    DecalStyle style;
    style.roughness = 0.4f;
    style.normalStrength = 0;
    style.wetness = 0;
    void spawnAt(DecalTarget t, Mat4 world, Vec3 at, uint layer = 0) {
        decals.spawnOnWorld(t, world, at, Vec3(0, 1, 0), Vec2(1.2f, 1.2f), 0.4f, 0, layer, style);
    }

    auto base = shoot("object_decals_base");
    if (!base.valid) return expect(false, "frame captured");
    // Half over the door's right edge, half over the body.
    spawnAt(door, doorRest, Vec3(-3.1f, 0, -2));
    spawnAt(skin, skinPose, Vec3(1, 0, -2));
    spawnAt(pane, panePose, Vec3(4.5f, 0, -2));
    spawnAt(tile, opaquePose, Vec3(4.5f, 0, 2));

    bool ok = true;
    useTargets = false;
    auto untargeted = shoot("object_decals_untargeted");
    ok &= expect(pixelsDiffering(base, untargeted) == 0, "object decals paint nothing without their target");
    useTargets = true;
    auto marked = shoot("object_decals_marked");
    authored = true;
    auto reference = shoot("object_decals_authored");
    authored = false;

    // 0.3 m inside the door, and 0.3 m inside the body, both under the decal.
    immutable Vec3 onDoor = Vec3(0.5f - 0.3f / 1.8f, 0, 0);
    immutable doorPx = pixelOf(doorRest, onDoor), bodyPx = decalPixel(-2.8f, 0, -2);
    writefln("    door: redness %s; body: max %s from no decal", rednessAt(marked, doorPx[0], doorPx[1]),
             windowDiff(marked, base, bodyPx[0], bodyPx[1]));
    ok &= expect(rednessAt(marked, doorPx[0], doorPx[1]) > 40, "object decal on its target");
    ok &= expect(windowDiff(marked, base, bodyPx[0], bodyPx[1]) == 0, "neighbour inside the decal box not painted");
    immutable skinPx = decalPixel(1, 0, -2);
    ok &= expect(rednessAt(marked, skinPx[0], skinPx[1]) > 40, "object decal on a skinned mesh");
    foreach (i, at; [Vec3(4.5f, 0, -2), Vec3(4.5f, 0, 2)]) {
        immutable px = decalPixel(at.x, at.y, at.z);
        immutable d = windowDiff(marked, reference, px[0], px[1]);
        writefln("    %s: max %s from the authored surface", i == 0 ? "glass" : "opaque", d);
        ok &= expect(d <= 2, i == 0 ? "glass: object decal blocks transmission like the authored pane"
                                    : "opaque: object decal equals the authored surface");
    }

    // The door swings away and the bone moves: the marks go with them.
    moved = true;
    palette[0] = boneMoved;
    useTargets = false;
    auto movedPlain = shoot("object_decals_moved_plain");
    useTargets = true;
    auto movedMarked = shoot("object_decals_moved");
    immutable doorNow = pixelOf(doorMoved, onDoor), doorThen = decalPixel(-3.4f, 0, -2);
    writefln("    moved door: redness %s; old place: max %s", rednessAt(movedMarked, doorNow[0], doorNow[1]),
             windowDiff(movedMarked, movedPlain, doorThen[0], doorThen[1]));
    ok &= expect(rednessAt(movedMarked, doorNow[0], doorNow[1]) > 40, "mark follows the moved piece");
    ok &= expect(windowDiff(movedMarked, movedPlain, doorThen[0], doorThen[1]) == 0, "nothing left where the piece was");
    immutable boneNow = pixelOf(skinPose * boneMoved, Vec3(0, 0, 0));
    writefln("    moved bone: redness %s; old place: max %s", rednessAt(movedMarked, boneNow[0], boneNow[1]),
             windowDiff(movedMarked, movedPlain, skinPx[0], skinPx[1]));
    ok &= expect(rednessAt(movedMarked, boneNow[0], boneNow[1]) > 40, "mark follows the bone");
    ok &= expect(windowDiff(movedMarked, movedPlain, skinPx[0], skinPx[1]) == 0, "nothing left where the bone was");

    // Newest on top, then clearing every target restores the image.
    spawnAt(tile, opaquePose, Vec3(4.5f, 0, 2), 1);
    auto newer = shoot("object_decals_newer");
    immutable tilePx = decalPixel(4.5f, 0, 2);
    ok &= expect(rednessAt(newer, tilePx[0], tilePx[1]) < -40, "newest object decal (green) on top");
    foreach (t; [door, body, skin, pane, tile]) decals.clearTarget(t);
    auto cleared = shoot("object_decals_cleared");
    ok &= expect(decals.objectLiveCount == 0, "clearTarget removes the decals");
    ok &= expect(pixelsDiffering(movedPlain, cleared) == 0, "cleared targets: same image as without decals");
    return ok;
}

/// A decal normal map is oriented along the decal's axes: rotated world and
/// object decals with a tilted normal map light like a surface authored with
