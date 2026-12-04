/// Object decals, normal frame, occlusion, and terrain decal checks.
module demo.render_checks.decals_objects;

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

/// the same normal along the same tangent.
bool checkDecalNormalFrame(ref App app) {
    import engine.graphics.decals : DecalReceiver, DecalRenderer, DecalStyle, DecalSystem, DecalTarget;
    import engine.math.vec : Vec2;
    import engine.scene.scene3d_textured : LOD_AUTO;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    // The decal adds its tangent-space X and Y to the flat surface normal:
    // (0.569, 0.176) over (0, 0, 1). The authored texel holds that normal.
    auto bumped = Texture.solid(app.gpu, 190, 147, 237);
    scope(exit) bumped.destroy();
    app.renderer.postSettings() = neutralPost();
    Material make(bool bumpy) {
        MaterialParams mp;
        mp.baseColor = [0.5f, 0.5f, 0.5f];
        mp.specularRoughness = 0.4f;
        mp.flags = bumpy ? MaterialFlags.normal : 0;
        return Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null,
                               bumpy ? &bumped : null, null, null);
    }
    auto flatMat = make(false), bumpyMat = make(true);
    scope(exit) { flatMat.destroy(); bumpyMat.destroy(); }

    auto alb = new ubyte[16 * 16 * 4], nrm = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        alb[i * 4 .. i * 4 + 4] = [255, 255, 255, 255];
        nrm[i * 4 .. i * 4 + 4] = [200, 150, 230, 255];
    }
    const(ubyte)[][1] albs = [alb], nrms = [nrm];
    auto decals = DecalSystem.create(8, 8, 4);
    auto dr = DecalRenderer.create(app.gpu, scene, albs[], nrms[], 16, 8, false, null, 8, 4);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    // World decals on the top row, object decals on the bottom row, at two rotations each.
    static immutable float[2] angles = [0.7f, 2.3f];
    static Vec3 at(size_t i) { return Vec3(i % 2 == 0 ? -2.5f : 2.5f, 0, i < 2 ? -1.8f : 1.8f); }
    DecalTarget[2] targets = [decals.createTargets(), decals.createTargets()];
    static Mat4 tile(Vec3 p) { return Mat4.translation(p.x, p.y, p.z) * Mat4.scaling(2.4f, 1, 2.4f); }
    DecalStyle style;
    style.tint = [0.5f, 0.5f, 0.5f, 1];
    style.roughness = 0.4f;
    style.normalBlend = 1;
    style.wetness = 0;
    // `turnedPose`: the same tile with its tangent a quarter turn off, which the check must tell apart.
    Mat4[4] authoredPose, turnedPose;
    foreach (i; 0 .. 4) {
        immutable slot = i < 2
            ? decals.spawn(at(i), Vec3(0, 1, 0), Vec2(1.6f, 1.6f), 0.4f, angles[i % 2], 0, style)
            : decals.spawnOnWorld(targets[i - 2], tile(at(i)), at(i), Vec3(0, 1, 0), Vec2(1.6f, 1.6f), 0.4f,
                                  angles[i % 2], 0, style);
        // The authored tile's tangent (its local X) is the decal's X axis.
        Mat4 m;
        if (i < 2) m.m = decals.ring[slot].gpu.model;
        else m = tile(at(i)) * () @trusted { Mat4 l; l.m = decals.objects[slot].gpu.model; return l; }();
        immutable x = Vec3(m.m[0], m.m[1], m.m[2]).normalized(), up = Vec3(0, 1, 0), z = x.cross(up);
        immutable p = at(i);
        authoredPose[i].m = [x.x * 2.4f, x.y * 2.4f, x.z * 2.4f, 0, 0, 1, 0, 0,
                             z.x * 2.4f, z.y * 2.4f, z.z * 2.4f, 0, p.x, p.y, p.z, 1];
        turnedPose[i].m = [z.x * 2.4f, z.y * 2.4f, z.z * 2.4f, 0, 0, 1, 0, 0,
                           -x.x * 2.4f, -x.y * 2.4f, -x.z * 2.4f, 0, p.x, p.y, p.z, 1];
    }

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    bool authored, turned;
    Shot shoot(string name) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            // Low and from the side: the tilt of the normal shows.
            lights.dir.direction = Vec3(1.0f, 0.35f, -0.5f).normalized();
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            static immutable float[4] plain = [1.0f, 0.0f, 0.0f, 0.0f];
            foreach (i; 0 .. 4) {
                DecalReceiver r;
                if (i >= 2 && !authored) r.target = targets[i - 2];
                if (authored)
                    scene.drawMatrix(quad, bumpyMat, turned ? turnedPose[i] : authoredPose[i], Color4.white, plain,
                                     LOD_AUTO, DecalReceiver(DecalTarget.init, 0));
                else
                    scene.drawMatrix(quad, flatMat, tile(at(i)), Color4.white, plain, LOD_AUTO, r);
            }
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    auto marked = shoot("decal_frame_marked");
    authored = true;
    auto reference = shoot("decal_frame_authored");
    turned = true;
    auto wrong = shoot("decal_frame_turned");
    if (!marked.valid || !reference.valid || !wrong.valid) return expect(false, "frame captured");
    bool ok = true;
    foreach (i; 0 .. 4) {
        immutable px = decalPixel(at(i).x, 0, at(i).z);
        immutable d = windowDiff(marked, reference, px[0], px[1]);
        immutable what = (i < 2 ? "world" : "object") ~ " decal normal at " ~ (i % 2 ? "2.3" : "0.7") ~ " rad";
        immutable off = windowDiff(marked, wrong, px[0], px[1]);
        writefln("    %s: max %s from the authored surface, %s from a quarter-turned tangent", what, d, off);
        ok &= expect(d <= 3, what ~ " follows the decal axes");
        ok &= expect(off > 8, what ~ ": a turned frame would show");
    }
    return ok;
}

/// Ambient occlusion darkens a decal like the surface it is part of, on the
/// opaque pass and on SSR materials.
bool checkDecalOcclusion(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    scope(exit) app.renderer.ambientOcclusion() = AoSettings.init;
    Material make(float[3] color, uint flags, uint receiver = uint.max) {
        MaterialParams mp;
        mp.baseColor = color;
        mp.specularRoughness = 0.8f;
        mp.flags = flags;
        mp.decalChannels = receiver;
        auto m = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
        m.renderState = RenderState(BlendMode.opaque);
        return m;
    }
    Material[2][2] mats = [
        [make([0.5f, 0.5f, 0.5f], 0), make([0.5f, 0.5f, 0.5f], MaterialFlags.ssr)],
        [make([1.0f, 0.0f, 0.0f], 0), make([1.0f, 0.0f, 0.0f], MaterialFlags.ssr)],
    ];
    auto wall = make([0.8f, 0.8f, 0.8f], 0, 0);
    scope(exit) {
        foreach (ref row; mats) foreach (ref m; row) m.destroy();
        wall.destroy();
    }

    auto red = new ubyte[16 * 16 * 4], flat = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        red[i * 4 .. i * 4 + 4] = [255, 0, 0, 255];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
    }
    const(ubyte)[][1] alb = [red], nrm = [flat];
    auto decals = DecalSystem.create(4);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 4);
    scope(exit) dr.destroy();
    () @trusted { dr.attach(scene); }();

    static immutable float[2] xs = [-2.5f, 2.5f];
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name, uint v, bool ao) {
        AoSettings settings;
        settings.enabled = ao;
        settings.radius = 1.5f;
        app.renderer.ambientOcclusion() = settings;
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 0.2f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            foreach (i, x; xs) {
                scene.draw(quad, mats[v][i], Vec3(x, 0, 0), Vec3(4, 1, 6));
                // A wall along the far side of the tile.
                scene.draw(cube, wall, Vec3(x, 0.75f, -1), Vec3(4, 1.5f, 0.3f));
            }
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    auto open = shoot("decals_ao_off", 1, false);
    auto authored = shoot("decals_ao_authored", 1, true);
    foreach (x; xs) {
        DecalStyle style;
        style.roughness = 0.8f;
        style.normalStrength = 0;
        style.wetness = 0;
        decals.spawn(Vec3(x, 0, -0.2f), Vec3(0, 1, 0), Vec2(3, 3), 0.4f, 0, 0, style);
    }
    auto marked = shoot("decals_ao_marked", 0, true);
    if (!open.valid || !authored.valid || !marked.valid) return expect(false, "frame captured");
    bool ok = true;
    static immutable string[2] names = ["opaque", "SSR"];
    foreach (i, x; xs) {
        // Floor at the foot of the wall.
        immutable c = decalPixel(x, 0, -0.65f);
        immutable occluded = windowDiff(open, authored, c[0], c[1]);
        immutable d = windowDiff(marked, authored, c[0], c[1]);
        writefln("    %s under occlusion: AO changes %s, max %s from the authored surface", names[i], occluded, d);
        ok &= expect(occluded > 4, names[i] ~ ": the wall occludes the floor");
        ok &= expect(d <= 2, names[i] ~ ": decal darkened like the authored surface");
    }
    return ok;
}

/// Decals on the terrain equal a terrain layer authored with the decal's material.
bool checkDecalTerrain(ref App app) {
    import engine.graphics.decals : DecalRenderer, DecalStyle, DecalSystem;
    import engine.math.vec : Vec2;
    import engine.terrain.heightmap : Heightmap, TerrainDesc;
    import engine.terrain.material : TerrainLayer, TerrainMaterial;
    import engine.terrain.renderer : TerrainRenderer, TerrainRenderSettings;
    import engine.terrain.splat : MAX_TERRAIN_LAYERS, SplatMap;
    import engine.terrain.terrain : Terrain;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    app.renderer.postSettings() = neutralPost();

    TerrainDesc td;
    td.chunkCells = 64;
    td.samplesX = td.samplesZ = 65;
    td.cellSize = 0.25f;
    td.origin = Vec3(-8, 0, -8);
    td.minHeight = 0;
    td.maxHeight = 10;
    auto splat = SplatMap.create(16, 16);
    foreach (i; 0 .. 16 * 16) splat.weights[i * MAX_TERRAIN_LAYERS] = 255;
    auto terrain = Terrain.create(Heightmap.create(td), splat);

    auto grey = new ubyte[16 * 16 * 4], redTex = new ubyte[16 * 16 * 4];
    auto flat = new ubyte[16 * 16 * 4], orm = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) {
        grey[i * 4 .. i * 4 + 4] = [128, 128, 128, 128];
        redTex[i * 4 .. i * 4 + 4] = [255, 0, 0, 128];
        flat[i * 4 .. i * 4 + 4] = [128, 128, 255, 255];
        orm[i * 4 .. i * 4 + 4] = [255, 102, 0, 255]; // roughness 0.4
    }
    TerrainLayer[1] layers;
    const(ubyte)[][1] greyL = [grey], redL = [redTex], flatL = [flat], ormL = [orm];
    auto greyMat = TerrainMaterial.create(app.gpu, layers[], greyL[], flatL[], ormL[], 16);
    scope(exit) greyMat.destroy();
    auto redMat = TerrainMaterial.create(app.gpu, layers[], redL[], flatL[], ormL[], 16);
    scope(exit) redMat.destroy();
    TerrainRenderSettings settings;
    settings.macroSize = 0; // the macro noise varies the layers, not the decals
    auto greyR = TerrainRenderer.create(app.gpu, scene, terrain, greyMat, settings);
    scope(exit) greyR.destroy();
    auto redR = TerrainRenderer.create(app.gpu, scene, terrain, redMat, settings);
    scope(exit) redR.destroy();

    const(ubyte)[][1] alb = [redTex], nrm = [flat];
    auto opaqueRed = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 16 * 16) opaqueRed[i * 4 .. i * 4 + 4] = [255, 0, 0, 255];
    alb[0] = opaqueRed;
    auto decals = DecalSystem.create(8);
    auto dr = DecalRenderer.create(app.gpu, scene, alb[], nrm[], 16, 8);
    scope(exit) dr.destroy();
    DecalStyle style;
    style.roughness = 0.4f;
    style.normalStrength = 0;
    style.wetness = 0;
    () @trusted { dr.attach(scene); }();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    Shot shoot(string name, ref TerrainRenderer r) {
        () @trusted { r.attach(scene, terrain); }();
        scope(exit) r.detach();
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0.2f, 1, 0.1f).normalized();
            lights.dir.intensity = 1.5f;
            lights.dir.castShadows = false;
            dr.update(decals, cam);
            scene.begin(cam);
            r.update(terrain, cam);
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    auto plain = shoot("decals_terrain_plain", greyR);
    if (!plain.valid) return expect(false, "frame captured");
    auto authored = shoot("decals_terrain_authored", redR);
    decals.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1.2f, 1.2f), 0.4f, 0, 0, style);
    auto marked = shoot("decals_terrain_marked", greyR);
    // A terrain on another channel is not painted.
    TerrainRenderSettings excluded = settings;
    excluded.decalChannels = 2;
    auto excludedR = TerrainRenderer.create(app.gpu, scene, terrain, greyMat, excluded);
    scope(exit) excludedR.destroy();
    decals.clear();
    style.channels = 1;
    decals.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1.2f, 1.2f), 0.4f, 0, 0, style);
    auto skipped = shoot("decals_terrain_channel", excludedR);

    immutable c = decalPixel(0, 0, 0), outside = decalPixel(3, 0, 0);
    immutable r = rednessAt(marked, c[0], c[1]);
    immutable d = windowDiff(marked, authored, c[0], c[1]);
    writefln("    terrain: redness %s, max %s from the authored surface", r, d);
    bool ok = expect(r > 40, "decal visible on terrain");
    ok &= expect(d <= 2, "terrain: decal equals the authored surface");
    ok &= expect(windowDiff(marked, plain, outside[0], outside[1]) == 0, "terrain outside the decal unchanged");
    ok &= expect(windowDiff(skipped, plain, c[0], c[1]) == 0, "terrain on another channel not painted");
    return ok;
}

/// Whole-object LOD: the trunk and crown of each tree pick the same level
/// (`StaticInstanceDesc.objectId` + `buildObjectLod`), on the GPU and CPU
/// paths. Each level is painted its own color; without the id (control) the
