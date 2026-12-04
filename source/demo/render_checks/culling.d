/// GPU static culling and object LOD render checks.
module demo.render_checks.culling;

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

/// vertex strides, both index formats and edited instances.
bool checkGpuCull(ref App app) {
    if (bench) return gpuCullScene(app, 40_000, 900, 64, true);
    immutable small = gpuCullScene(app, 4000, 140, 4, true);
    // Many groups, like a city: no edits, just the image.
    immutable city = gpuCullScene(app, 40_000, 400, 64, false);
    return small && city;
}

private bool gpuCullScene(ref App app, uint total, float area, uint matCount, bool edits) {
    import std.math : cos, sin;
    import std.random : Random, uniform;
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto px = new ubyte[16 * 16 * 4];
    foreach (i; 0 .. 256) {
        px[i * 4 .. i * 4 + 4] = 255;
        if ((i / 4 + i / 64) % 2) px[i * 4 + 3] = 0;
    }
    auto holes = Texture.fromPixels(app.gpu, px, 16, 16);
    scope(exit) holes.destroy();

    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    // 16-bit, stride 32, with a two-level chain inside one index buffer.
    auto ball = lodSphere(app, 24, 12);
    scope(exit) ball.destroy();
    // 32-bit indices (more than 65536 vertices) and stride 48.
    auto tan = TexMesh.sphere(app.gpu, 16, 8, true);
    scope(exit) tan.destroy();
    auto dense = TexMesh.sphere(app.gpu, 320, 210);
    scope(exit) dense.destroy();
    auto tri = oddTriangle(app);
    scope(exit) tri.destroy();

    auto layout = scene.materialLayout();
    immutable shader = scene.createSurfaceShader(`
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
fn displaceEx(d: DisplaceIn) -> vec3<f32> { return d.localPos + vec3<f32>(0.2 * d.localPos.y, 0.0, 0.0); }
`);
    if (shader == 0) return expect(false, "surface shader compiles");
    Material make(float r, float g, float b, bool mask, uint sh, bool ds) {
        MaterialParams mp;
        mp.baseColor = [r, g, b];
        auto m = Material.create(app.gpu, layout, sampler, mask ? holes : white, mp, null, null, null, null);
        m.surfaceShader = sh;
        m.renderState = RenderState(BlendMode.opaque, true, ds, mask);
        m.displacementBound = sh ? 0.5f : 0;
        return m;
    }
    auto red = make(0.7f, 0.2f, 0.2f, false, 0, false);
    scope(exit) red.destroy();
    auto green = make(0.2f, 0.7f, 0.2f, true, 0, true);
    scope(exit) green.destroy();
    auto blue = make(0.2f, 0.3f, 0.8f, false, shader, false);
    scope(exit) blue.destroy();
    auto grey = make(0.5f, 0.5f, 0.5f, false, 0, true);
    scope(exit) grey.destroy();

    enum M = 6;
    auto extra = new Material[matCount > 4 ? matCount - 4 : 0];
    foreach (i, ref e; extra) {
        auto m = make(0.2f + 0.01f * i, 0.5f, 0.3f, i % 4 == 1, i % 8 == 2 ? shader : 0, i % 3 == 0);
        import core.lifetime : move;
        move(m, e);
    }
    scope(exit) foreach (ref e; extra) e.destroy();
    auto meshes = new TexMesh*[M];
    auto mats = new Material*[matCount];
    () @trusted {
        meshes[0] = &cube; meshes[1] = &quad; meshes[2] = &ball; meshes[3] = &tan; meshes[4] = &dense; meshes[5] = &tri;
        mats[0] = &red; mats[1] = &green; mats[2] = &blue; mats[3] = &grey;
        foreach (i, ref e; extra) mats[4 + i] = &e;
    }();
    writefln("  scene: %s instances, %s materials", total, matCount);
    auto rng = Random(5);
    auto descs = new StaticInstanceDesc[total];
    foreach (i, ref d; descs) {
        d.mesh = total > 4000 ? [0u, 1, 2, 3, 5][uniform(0, 5, rng)] : (i % 400 == 0 ? 4 : [0u, 1, 2, 3, 5][uniform(0, 5, rng)]);
        d.material = uniform(0, matCount, rng);
        immutable sc = uniform(0.5f, 3.0f, rng);
        d.model = Mat4.translation(uniform(-area, area, rng), uniform(0.2f, 6.0f, rng), uniform(-area, area, rng))
            * Mat4.rotationY(uniform(0.0f, 6.28f, rng)) * Mat4.scaling(sc, sc, sc);
    }
    StaticInstanceBuffer build(bool gpu, bool parity) {
        StaticBuildOptions o;
        o.cellSize = total > 4000 ? 64 : 32;
        o.gpuCull = gpu;
        o.rangeLodParity = parity;
        return StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
    }
    auto cpu = build(false, false);
    scope(exit) cpu.destroy();
    auto gpu = build(true, false);
    scope(exit) gpu.destroy();
    auto parity = build(true, true);
    scope(exit) parity.destroy();
    if (!gpu.gpuCulled) {
        writeln("  GPU culling not supported by this adapter: skipped");
        return true;
    }
    LightList lights;
    scope(exit) lights.release();
    lights.dirEnabled = true;
    lights.dir.direction = Vec3(0.6f, 1, 0.3f).normalized();
    lights.dir.intensity = 3;
    lights.dir.castShadows = true;
    lights.dir.cascades.count = 3;
    lights.dir.cascades.maxDistance = 120;
    Vec3 eye, dirv;
    void frameOf(ref FrameContext f, ref StaticInstanceBuffer b) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.3f, 400.0f);
        cam.lookAt(eye, eye + dirv);
        scene.begin(cam);
        scene.draw(quad, grey, Vec3(0, 0, 0), Vec3(area * 2, 1, area * 2));
        scene.submitStatic(b);
        scene.renderShadows(f, lights);
        scene.end(f);
    }
    if (bench) {
        eye = Vec3(0, 8, 0);
        dirv = Vec3(0.3f, -0.1f, 1).normalized();
        static immutable zones = ["scene.", "gpu.scene.opaque.static", "gpu.shadows", "gpu.staticCull", "renderer.", "frame"];
        timeZones(app, "static CPU 40k", zones, (ref FrameContext f) { frameOf(f, cpu); });
        writefln("    draws %s shadow draws %s", scene.stats.drawCalls, scene.stats.shadowDrawCalls);
        timeZones(app, "static GPU 40k", zones, (ref FrameContext f) { frameOf(f, gpu); });
        writefln("    draws %s shadow draws %s", scene.stats.drawCalls, scene.stats.shadowDrawCalls);
        return true;
    }
    uint[2] compare(string name, ref StaticInstanceBuffer a, ref StaticInstanceBuffer b, uint warmup) {
        auto sa = capture(app, name ~ "_a", (ref FrameContext f) { frameOf(f, a); }, warmup);
        auto sb = capture(app, name ~ "_b", (ref FrameContext f) { frameOf(f, b); }, warmup);
        if (!sa.valid || !sb.valid) return [uint.max, 0];
        uint diff = 0, worst = 0;
        foreach (i; 0 .. sa.px.length / 4) {
            uint d = 0;
            foreach (c; 0 .. 3) {
                immutable e = abs(cast(int) sa.px[i * 4 + c] - cast(int) sb.px[i * 4 + c]);
                if (e > d) d = e;
            }
            if (d > 0) diff++;
            if (d > worst) worst = d;
        }
        return [diff, worst];
    }
    bool ok = true;
    uint worstParity = 0, worstInst = 0, parityDiff = 0, instDiff = 0;
    void views(bool withLods) {
        foreach (k; 0 .. 8) {
            immutable float a = k * 0.8f;
            eye = k < 6 ? Vec3(0, 5, 0) : Vec3(k == 6 ? 90 : -110, 12, k == 6 ? -60 : 100);
            dirv = Vec3(sin(a), -0.15f, cos(a)).normalized();
            immutable p = compare("gpucull_parity", cpu, parity, 0);
            if (p[0] > parityDiff) parityDiff = p[0];
            if (p[1] > worstParity) worstParity = p[1];
            if (withLods) continue;
            immutable i = compare("gpucull", cpu, gpu, 0);
            if (i[0] > instDiff) instDiff = i[0];
            if (i[1] > worstInst) worstInst = i[1];
        }
    }
    views(true);
    writefln("  with LODs, range decisions: max %s px differ, max step %s", parityDiff, worstParity);
    ok &= expect(parityDiff == 0, "GPU path equals the CPU path with the same decisions");
    // Per-instance decisions: equal images need equal LODs, so drop the chain.
    scene.setLodBias(1e6f);
    views(false);
    writefln("  LOD 0, per instance: max %s px differ, max step %s", instDiff, worstInst);
    ok &= expect(instDiff == 0, "per-instance culling never drops a visible instance");
    // The GPU must keep at least what is needed and at most what the ranges keep.
    uint drawnInstances(ref StaticInstanceBuffer b) @trusted {
        uint n = 0;
        auto a = b.gpuData.readArgs(app.gpu, 0);
        foreach (i; 0 .. a.length / 5) n += a[i * 5 + 1];
        return n;
    }
    // The CPU path has no displacement slack: compare the counts without it.
    foreach (m; mats) m.displacementBound = 0;
    compare("gpucull_count", gpu, parity, 0);
    immutable nInst = drawnInstances(gpu), nRange = drawnInstances(parity);
    auto cpuFrame = capture(app, "gpucull_count_cpu", (ref FrameContext f) { frameOf(f, cpu); });
    immutable nCpu = scene.stats.staticInstancesVisible;
    writefln("  camera instances: per instance %s, range decisions %s, CPU path %s", nInst, nRange, nCpu);
    ok &= expect(nRange == nCpu, "range decisions draw exactly the CPU path's instances");
    ok &= expect(nInst > 0 && nInst <= nCpu, "per-instance culling only removes");
    foreach (m; mats) m.displacementBound = m.surfaceShader ? 0.5f : 0;
    compare("gpucull_count", gpu, parity, 0);
    immutable nSlack = drawnInstances(gpu);
    ok &= expect(nSlack > nInst, "displacementBound keeps more instances at the border");
    if (!edits) return ok;
    // Control: removing instances on one side must be seen.
    eye = Vec3(0, 5, 0);
    dirv = Vec3(0, -0.15f, 1).normalized();
    foreach (i; 0 .. 400) gpu.hideInstance(i);
    immutable hidden = compare("gpucull_control", cpu, gpu, 0);
    writefln("  control: 400 hidden instances change %s px", hidden[0]);
    ok &= expect(hidden[0] > 500, "the comparison sees missing instances (control)");
    foreach (i; 0 .. 400) cpu.hideInstance(i);
    ok &= expect(compare("gpucull_hidden", cpu, gpu, 0)[0] == 0, "hidden instances match");
    // A moved instance (inside its cell) takes its culling volume along.
    foreach (i; 400 .. 800) {
        auto m = Mat4.translation(0, 4, 0) * descs[i].model;
        cpu.updateInstance(i, m);
        gpu.updateInstance(i, m);
    }
    ok &= expect(compare("gpucull_moved", cpu, gpu, 0)[0] == 0, "moved instances match");
    // Culling changed after the build.
    scene.setLodBias(1);
    parity.setMeshCull(0, 40, 0);
    cpu.setMeshCull(0, 40, 0);
    parity.setMeshCull(1, 0, 12);
    cpu.setMeshCull(1, 0, 12);
    foreach (i; 0 .. 400) parity.hideInstance(i);
    foreach (i; 400 .. 800) parity.updateInstance(i, Mat4.translation(0, 4, 0) * descs[i].model);
    ok &= expect(compare("gpucull_ranges", cpu, parity, 0)[0] == 0, "distance and pixel culling match");
    return ok;
}

/// Shadow casters of GPU-culled buffers that share a surface shader are drawn

/// parts of some tree disagree.
bool checkObjectLod(ref App app) {
    import engine.graphics.object_lod : buildObjectLod, ObjectLod, ObjectLodSettings;
    import std.math : cos, PI, sin;
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    // Crown: a fine sphere of radius 1.5 at y = 4. Trunk: a 0.6 x 3 x 0.6 box.
    TexVert[] crown;
    uint[] ci;
    enum seg = 48, ring = 24;
    foreach (y; 0 .. ring + 1) foreach (x; 0 .. seg + 1) {
        immutable float phi = cast(float) PI * y / ring, th = 2 * cast(float) PI * x / seg;
        immutable float nx = sin(phi) * cos(th), ny = cos(phi), nz = sin(phi) * sin(th);
        crown ~= TexVert([nx * 1.5f, ny * 1.5f + 4, nz * 1.5f], [nx, ny, nz], [cast(float) x / seg, cast(float) y / ring]);
    }
    foreach (y; 0 .. ring) foreach (x; 0 .. seg) {
        immutable a = y * (seg + 1) + x, b = a + seg + 1;
        ci ~= [a, b, a + 1, a + 1, b, b + 1];
    }
    import engine.graphics.texmesh : texCubeIndices, texCubeVertices;
    TexVert[] trunk;
    foreach (v; texCubeVertices) {
        TexVert w = v;
        w.pos = [v.pos[0] * 0.6f, (v.pos[1] + 0.5f) * 3, v.pos[2] * 0.6f];
        trunk ~= w;
    }
    uint[] ti;
    foreach (i; texCubeIndices) ti ~= i;
    ObjectLodSettings ls;
    ls.levels = 3;
    auto lod = buildObjectLod([crown, trunk], [ci, ti], ls);
    writefln("  levels: %s triangles, errors %s", [lod.triangles(0), lod.triangles(1), lod.triangles(2)], lod.errors);
    // One vertex copy per level, painted: crown R, G, B; trunk RG, RB, GB.
    static immutable ubyte[4][3][2] paint = [
        [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255]],
        [[255, 255, 0, 255], [255, 0, 255, 255], [0, 255, 255, 255]]];
    TexMesh[2] parts;
    foreach (pi; 0 .. 2) {
        const p = &lod.parts[pi];
        TexVert[] v;
        ubyte[4][] col;
        uint[] idx;
        uint[3] first, count;
        foreach (l, level; p.levels) {
            immutable base = cast(uint) v.length;
            v ~= p.vertices;
            foreach (_; 0 .. p.vertices.length) col ~= paint[pi][l];
            first[l] = cast(uint) idx.length;
            foreach (i; level) idx ~= base + i;
            count[l] = cast(uint) level.length;
        }
        parts[pi] = TexMesh.fromData(app.gpu, v, idx);
        parts[pi].setLodChain(first[], count[], lod.errors[0 .. 3], 1);
        parts[pi].setVertexColors(app.gpu, col);
    }
    scope(exit) foreach (ref m; parts) m.destroy();
    MaterialParams mp;
    mp.flags = MaterialFlags.unlit;
    auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    mat.renderState = RenderState(BlendMode.opaque, true, true, false);
    auto meshes = new TexMesh*[2];
    auto mats = new Material*[1];
    () @trusted { meshes[0] = &parts[0]; meshes[1] = &parts[1]; mats[0] = &mat; }();
    enum trees = 20;
    float[trees] dist;
    foreach (t; 0 .. trees) dist[t] = 8.0f * (200.0f / 8.0f) ^^ (t / cast(float) (trees - 1));
    Mat4 placed(size_t t) { return Mat4.translation(0, 0, -dist[t]); }
    // Returns per tree [crown level, trunk level] (-1 = not seen).
    int[2][trees] levelsOf(bool gpuCull, bool withId, string tag) {
        StaticInstanceDesc[] descs;
        foreach (t; 0 .. trees)
            foreach (pi; 0 .. 2) {
                StaticInstanceDesc d;
                d.mesh = cast(uint) pi;
                d.model = placed(t);
                d.objectId = withId ? cast(uint) t + 1 : 0;
                descs ~= d;
            }
        StaticBuildOptions o;
        o.gpuCull = gpuCull;
        auto sib = StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
        scope(exit) sib.destroy();
        Mat4 hidden;
        hidden.m[] = 0;
        int[2][trees] result;
        foreach (t; 0 .. trees) {
            foreach (j; 0 .. descs.length) sib.updateInstance(j, j / 2 == t ? placed(t) : hidden);
            void frameOf(ref FrameContext f) {
                Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.1f, 400.0f);
                cam.lookAt(Vec3(0, 3, 0), Vec3(0, 3, -1));
                scene.begin(cam);
                scene.submitStatic(sib);
                scene.end(f);
            }
            auto shot = capture(app, null, &frameOf);
            uint[3][2] hits;
            if (shot.valid)
                foreach (i; 0 .. shot.px.length / 4) {
                    immutable r = shot.px[i * 4] > 128, g = shot.px[i * 4 + 1] > 128, b = shot.px[i * 4 + 2] > 128;
                    foreach (pi; 0 .. 2) foreach (l; 0 .. 3)
                        if (r == (paint[pi][l][0] > 0) && g == (paint[pi][l][1] > 0) && b == (paint[pi][l][2] > 0))
                            hits[pi][l]++;
                }
            foreach (pi; 0 .. 2) {
                int best = -1;
                foreach (l; 0 .. 3) if (hits[pi][l] > 0 && (best < 0 || hits[pi][l] > hits[pi][best])) best = cast(int) l;
                result[t][pi] = best;
            }
        }
        writefln("  %s: %s", tag, result);
        return result;
    }
    bool ok = true;
    bool agree(int[2][trees] r, bool all) {
        uint same = 0, seen = 0;
        foreach (t; 0 .. trees)
            if (r[t][0] >= 0 && r[t][1] >= 0) { seen++; if (r[t][0] == r[t][1]) same++; }
        return all ? seen == trees && same == seen : same < seen;
    }
    immutable gpu = levelsOf(true, true, "gpu, objectId");
    ok &= expect(agree(gpu, true), "GPU culling: every tree draws trunk and crown at one level");
    ok &= expect(gpu[0][0] == 0 && gpu[trees - 1][0] == 2, "near trees full, far trees at the last level");
    ok &= expect(agree(levelsOf(false, true, "cpu, objectId"), true), "CPU path: every tree at one level");
    ok &= expect(agree(levelsOf(true, false, "gpu, no id"), false), "control: without the id some tree mixes levels");
    return ok;
}

