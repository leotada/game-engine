/// Shadow batching, closed backfaces, derived meshes, and thin-wall checks.
module demo.render_checks.shadows;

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

/// together (`vs_shadow_table`), each with its own material's `surfaceParams`.
bool checkShadowBatch(ref App app) {
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    immutable shader = scene.createSurfaceShader(`
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
fn displaceEx(d: DisplaceIn) -> vec3<f32> {
    return d.localPos + vec3<f32>(surfaceParams.p0.x * (d.localPos.y + 0.5), 0.0, surfaceParams.p0.y * (d.localPos.y + 0.5));
}
`);
    if (shader == 0) return expect(false, "surface shader compiles");
    auto layout = scene.materialLayout();
    MaterialParams mp;
    mp.baseColor = [0.6f, 0.6f, 0.6f];
    auto ground = Material.create(app.gpu, layout, sampler, white, mp, null, null, null, null);
    scope(exit) ground.destroy();
    enum M = 8;
    auto mats = new Material[M];
    scope(exit) foreach (ref m; mats) m.destroy();
    auto ptrs = new Material*[M];
    void setParams(bool same) {
        foreach (i, ref m; mats) {
            float[16] p = 0;
            p[0] = same ? 0.0f : -1.6f + 0.45f * i;
            p[1] = same ? 0.0f : 0.8f - 0.2f * i;
            m.updateSurfaceParams(app.gpu, p);
        }
    }
    foreach (i, ref m; mats) {
        mp.baseColor = [0.3f + 0.05f * i, 0.4f, 0.5f];
        auto x = Material.create(app.gpu, layout, sampler, white, mp, null, null, null, null);
        x.surfaceShader = shader;
        x.displacementBound = 2.0f;
        import core.lifetime : move;
        move(x, m);
    }
    () @trusted { foreach (i, ref m; mats) ptrs[i] = &m; }();
    setParams(false);
    auto meshes = new TexMesh*[1];
    () @trusted { meshes[0] = &cube; }();
    StaticInstanceDesc[] descs;
    foreach (z; 0 .. 12) foreach (x; 0 .. 12) {
        StaticInstanceDesc d;
        d.mesh = 0;
        d.material = cast(uint) ((x + z * 3) % M);
        d.model = Mat4.translation(-11.0f + 2.0f * x, 2.0f, -11.0f + 2.0f * z) * Mat4.scaling(0.4f, 4.0f, 0.4f);
        descs ~= d;
    }
    StaticBuildOptions o;
    o.cellSize = 8;
    o.gpuCull = true;
    auto sib = StaticInstanceBuffer.build(app.gpu, meshes, ptrs, descs, o);
    scope(exit) sib.destroy();
    if (!sib.gpuCulled) {
        writeln("  GPU culling not supported by this adapter: skipped");
        return true;
    }
    LightList lights;
    scope(exit) lights.release();
    lights.dirEnabled = true;
    lights.dir.direction = Vec3(0.5f, 1, 0.35f).normalized();
    lights.dir.intensity = 3;
    lights.dir.castShadows = true;
    lights.dir.cascades.count = 2;
    lights.dir.cascades.maxDistance = 80;
    void frameOf(ref FrameContext f) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.3f, 200.0f);
        cam.lookAt(Vec3(0, 30, 18), Vec3(0, 0, 0));
        scene.begin(cam);
        scene.draw(quad, ground, Vec3(0, 0, 0), Vec3(60, 1, 60));
        scene.submitStatic(sib);
        scene.renderShadows(f, lights);
        scene.end(f);
    }
    uint differ(ref const Shot a, ref const Shot b) {
        if (!a.valid || !b.valid || a.px.length != b.px.length) return uint.max;
        uint n = 0;
        foreach (i; 0 .. a.px.length / 4)
            foreach (c; 0 .. 3)
                if (a.px[i * 4 + c] != b.px[i * 4 + c]) { n++; break; }
        return n;
    }
    bool ok = true;
    scene.batchShadowCasters = true;
    auto batched = capture(app, "shadowbatch_on", &frameOf);
    immutable drawsOn = scene.stats.shadowDrawCalls;
    scene.batchShadowCasters = false;
    auto single = capture(app, "shadowbatch_off", &frameOf);
    immutable drawsOff = scene.stats.shadowDrawCalls;
    scene.batchShadowCasters = true;
    setParams(true);
    auto same = capture(app, "shadowbatch_control", &frameOf);
    setParams(false);
    immutable d = differ(batched, single), control = differ(batched, same);
    writefln("  shadow draws batched %s, per material %s; batched vs per material %s px, control %s px",
             drawsOn, drawsOff, d, control);
    ok &= expect(d == 0, "batched shadows equal the per-material shadows");
    ok &= expect(control > 500, "each material's surfaceParams move its shadows (control)");
    ok &= expect(drawsOn < drawsOff, "fewer shadow draws when batched");
    return ok;
}

/// Double-sided materials skip the back faces of closed meshes: same image from
/// outside, nothing drawn from inside unless `drawClosedBackFaces`; open meshes
/// keep both sides.
bool checkClosedBackFaces(ref App app) {
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto ball = TexMesh.sphere(app.gpu, 24, 12);
    scope(exit) ball.destroy();
    bool ok = expect(cube.closed && ball.closed && !quad.closed, "cube and sphere are closed, the quad is open");
    MaterialParams mp;
    mp.baseColor = [0.8f, 0.3f, 0.2f];
    mp.flags = MaterialFlags.unlit;
    auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    mat.renderState = RenderState(BlendMode.opaque, true, true, false);
    auto meshes = new TexMesh*[2];
    auto mats = new Material*[1];
    () @trusted { meshes[0] = &cube; meshes[1] = &ball; mats[0] = &mat; }();
    StaticInstanceDesc[] descs;
    foreach (i; 0 .. 6) {
        StaticInstanceDesc d;
        d.mesh = i % 2;
        d.material = 0;
        d.model = Mat4.translation(-5.0f + 2.0f * i, 0.0f, -4.0f) * Mat4.scaling(1.5f, 1.5f, 1.5f);
        descs ~= d;
    }
    StaticBuildOptions o;
    o.gpuCull = true;
    auto sib = StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
    scope(exit) sib.destroy();
    Vec3 eye, at;
    void frameOf(ref FrameContext f) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.05f, 100.0f);
        cam.lookAt(eye, at);
        scene.begin(cam);
        scene.draw(cube, mat, Vec3(0, 0, 2), Vec3(1.5f, 1.5f, 1.5f), Color4.white, 0.6f);
        scene.draw(ball, mat, Vec3(3, 0, 2), Vec3(1.5f, 1.5f, 1.5f));
        scene.draw(quad, mat, Vec3(-3, 0.5f, 2), Vec3(2, 1, 2));  // seen from below
        scene.draw(cube, mat, Vec3(0, 0, 40), Vec3(10, 10, 10)); // the camera goes inside
        scene.submitStatic(sib);
        scene.end(f);
    }
    uint lit(ref const Shot a) {
        uint n = 0;
        foreach (i; 0 .. a.px.length / 4) if (a.px[i * 4] > 40) n++;
        return n;
    }
    uint differ(ref const Shot a, ref const Shot b) {
        if (!a.valid || !b.valid) return uint.max;
        uint n = 0;
        foreach (i; 0 .. a.px.length / 4)
            foreach (c; 0 .. 3)
                if (a.px[i * 4 + c] != b.px[i * 4 + c]) { n++; break; }
        return n;
    }
    eye = Vec3(0, -1.5f, 9);
    at = Vec3(0, 0, 0);
    mat.drawClosedBackFaces = false;
    auto outCull = capture(app, "backfaces_out", &frameOf);
    mat.drawClosedBackFaces = true;
    auto outKeep = capture(app, "backfaces_out_keep", &frameOf);
    eye = Vec3(0, 0, 40);
    at = Vec3(0, 0, 50);
    mat.drawClosedBackFaces = false;
    auto inCull = capture(app, "backfaces_in", &frameOf);
    mat.drawClosedBackFaces = true;
    auto inKeep = capture(app, "backfaces_in_keep", &frameOf);
    mat.drawClosedBackFaces = false;
    immutable dOut = differ(outCull, outKeep);
    writefln("  outside: %s px differ; inside: %s lit px culled, %s kept; open quad from below: %s lit px",
             dOut, lit(inCull), lit(inKeep), lit(outCull));
    ok &= expect(dOut == 0, "same image from outside");
    ok &= expect(lit(inKeep) > lit(inCull) + 50_000, "back faces skipped inside a closed mesh (control: kept with the flag)");
    ok &= expect(lit(outCull) > 20_000, "open and closed meshes drawn from outside");
    return ok;
}

/// `TexMesh.derive` draws exactly like a fresh upload of the same vertices,
/// keeps the topology, colors and closedness of its source, recolors without
/// touching the source's colors, and survives destruction in any order.
bool checkDeriveMesh(ref App app) {
    import engine.graphics.texmesh : Closedness;
    import std.math : cos, PI, sin;
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    // A ball with per-vertex colors and shadow indices: every buffer `derive` shares.
    enum seg = 48, ring = 24;
    TexVert[] rest;
    ubyte[4][] colors;
    foreach (y; 0 .. ring + 1) foreach (x; 0 .. seg + 1) {
        immutable float phi = cast(float) PI * y / ring, th = 2 * cast(float) PI * x / seg;
        immutable float nx = sin(phi) * cos(th), ny = cos(phi), nz = sin(phi) * sin(th);
        rest ~= TexVert([nx, ny, nz], [nx, ny, nz], [cast(float) x / seg, cast(float) y / ring]);
        colors ~= cast(ubyte[4]) [cast(ubyte) (255 * x / seg), cast(ubyte) (255 * y / ring), 128, 255];
    }
    ushort[] idx;
    foreach (y; 0 .. ring) foreach (x; 0 .. seg) {
        immutable ushort a = cast(ushort) (y * (seg + 1) + x), b = cast(ushort) (a + seg + 1);
        idx ~= [a, cast(ushort) (a + 1), b, cast(ushort) (a + 1), cast(ushort) (b + 1), b];
    }
    // Dent the side facing the camera.
    TexVert[] dented = rest.dup;
    foreach (ref v; dented) if (v.pos[2] > 0.3f) v.pos[2] = 0.3f + (v.pos[2] - 0.3f) * 0.2f;
    auto source = TexMesh.fromData(app.gpu, rest, idx, idx);
    source.setVertexColors(app.gpu, colors);
    auto derived = TexMesh.derive(app.gpu, source, dented);
    scope(exit) derived.destroy();
    auto fresh = TexMesh.fromData(app.gpu, dented, idx, idx, Closedness.closed);
    scope(exit) fresh.destroy();
    fresh.setVertexColors(app.gpu, colors);
    auto restCopy = TexMesh.fromData(app.gpu, rest, idx, idx, Closedness.closed);
    scope(exit) restCopy.destroy();
    restCopy.setVertexColors(app.gpu, colors);
    bool ok = expect(source.closed && derived.closed, "the derived mesh inherits closed");
    ok &= expect(derived.colorLodRange().count == source.colorLodRange().count && derived.hasVertexColors
                 && derived.shadowDrawBytes() == source.shadowDrawBytes(),
                 "the derived mesh has the source's index counts and colors");
    ok &= expect(derived.localBounds.max.z < source.localBounds.max.z - 0.5f,
                 "the derived bounds follow the new vertices");
    MaterialParams mp;
    mp.baseColor = [1, 1, 1];
    mp.flags = MaterialFlags.unlit;
    auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    TexMesh* shown;
    void frameOf(ref FrameContext f) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.05f, 100.0f);
        cam.lookAt(Vec3(0.6f, 0.4f, 4), Vec3(0, 0, 0));
        scene.begin(cam);
        () @trusted { scene.draw(*shown, mat, Vec3(0, 0, 0), Vec3(1, 1, 1)); }();
        scene.end(f);
    }
    uint differ(ref const Shot a, ref const Shot b) {
        if (!a.valid || !b.valid) return uint.max;
        uint n = 0;
        foreach (i; 0 .. a.px.length / 4)
            foreach (c; 0 .. 3)
                if (a.px[i * 4 + c] != b.px[i * 4 + c]) { n++; break; }
        return n;
    }
    Shot shot(TexMesh* m, string name) {
        () @trusted { shown = m; }();
        return capture(app, name, &frameOf);
    }
    Shot fromDerived, fromFresh, fromRest;
    () @trusted {
        fromDerived = shot(&derived, "derive");
        fromFresh = shot(&fresh, "derive_fresh");
        fromRest = shot(&restCopy, "derive_rest");
    }();
    immutable same = differ(fromDerived, fromFresh), control = differ(fromDerived, fromRest);
    writefln("  derived vs fresh upload: %s px differ; dented vs rest (control): %s px", same, control);
    ok &= expect(same == 0, "a derived mesh draws like a fresh upload of its vertices");
    ok &= expect(control > 2_000, "the dent shows (control)");
    // Recolor the copy: it gets its own color buffer, the source keeps its colors.
    ubyte[4][] red = colors.dup;
    foreach (ref c; red) c = [255, c[1] / 4, 0, 255];
    derived.setVertexColors(app.gpu, red);
    fresh.setVertexColors(app.gpu, red);
    Shot srcAfter, restAfter, derivedRed, freshRed;
    () @trusted {
        srcAfter = shot(&source, "derive_source_after");
        restAfter = shot(&restCopy, "derive_rest_after");
        derivedRed = shot(&derived, "derive_red");
        freshRed = shot(&fresh, "derive_fresh_red");
    }();
    immutable srcSame = differ(srcAfter, restAfter), redSame = differ(derivedRed, freshRed);
    immutable redControl = differ(derivedRed, fromDerived);
    writefln("  after recoloring the copy: source vs rest %s px, copy vs fresh %s px, recolor (control) %s px",
             srcSame, redSame, redControl);
    ok &= expect(srcSame == 0, "recoloring a derived mesh leaves its source's colors");
    ok &= expect(redSame == 0 && redControl > 2_000, "the derived mesh shows its new colors");
    // Destroy in any order: a copy of the copy outlives both.
    source.destroy();
    auto second = TexMesh.derive(app.gpu, derived, rest);
    scope(exit) second.destroy();
    derived.destroy();
    restCopy.setVertexColors(app.gpu, red);
    Shot fromSecond, restRed;
    () @trusted {
        fromSecond = shot(&second, "derive_second");
        restRed = shot(&restCopy, "derive_rest_red");
    }();
    immutable chain = differ(fromSecond, restRed);
    writefln("  copy of a copy after both were destroyed vs fresh upload: %s px", chain);
    ok &= expect(chain == 0, "shared buffers live until the last mesh holding them is destroyed");
    return ok;
}

/// Thin-walled foliage lit from behind takes one shadow tap for its back side:
/// close to the full lookup, and still shadowed by what blocks the sun.
bool checkThinWall(ref App app) {
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    MaterialParams lp;
    lp.baseColor = [0.2f, 0.5f, 0.15f];
    lp.flags = MaterialFlags.thinWalled;
    lp.subsurfaceWeight = 0.6f;
    lp.subsurfaceColor = [0.4f, 0.8f, 0.2f];
    lp.subsurfaceRadius = 0.35f;
    lp.transmissionThickness = 0.08f;
    auto leaf = Material.create(app.gpu, scene.materialLayout(), sampler, white, lp, null, null, null, null);
    scope(exit) leaf.destroy();
    leaf.renderState = RenderState(BlendMode.opaque, true, true, false);
    MaterialParams bp;
    bp.baseColor = [0.3f, 0.3f, 0.3f];
    auto block = Material.create(app.gpu, scene.materialLayout(), sampler, white, bp, null, null, null, null);
    scope(exit) block.destroy();
    LightList lights;
    scope(exit) lights.release();
    lights.dirEnabled = true;
    lights.dir.direction = Vec3(0, 0.25f, -1).normalized(); // the sun is behind the leaf
    lights.dir.intensity = 4;
    lights.dir.castShadows = true;
    lights.dir.cascades.count = 2;
    lights.dir.cascades.maxDistance = 40;
    void frameOf(ref FrameContext f) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.1f, 100.0f);
        cam.lookAt(Vec3(0, 0, 5), Vec3(0, 0, 0));
        scene.begin(cam);
        // The leaf faces the camera (+Z); the slab blocks the sun on its left half.
        scene.drawMatrix(quad, leaf, Mat4.rotationX(1.5707964f) * Mat4.scaling(4, 1, 3), Color4.white);
        scene.drawMatrix(cube, block, Mat4.translation(-2.2f, 0.5f, -3) * Mat4.scaling(4, 6, 0.2f), Color4.white);
        scene.renderShadows(f, lights);
        scene.end(f);
    }
    float mean(ref const Shot a, uint x0, uint x1) {
        double t = 0;
        uint n = 0;
        foreach (y; WIN_H / 2 - 40 .. WIN_H / 2 + 40)
            foreach (x; x0 .. x1) { t += a.luma(x, y); n++; }
        return cast(float) (t / n);
    }
    auto fast = capture(app, "thinwall", &frameOf);
    leaf.updateParams(app.gpu, () { auto q = lp; q.flags |= MaterialFlags.fullBackShadow; return q; }());
    auto full = capture(app, "thinwall_full", &frameOf);
    leaf.updateParams(app.gpu, lp);
    if (!fast.valid || !full.valid) return expect(false, "frames captured");
    immutable lx0 = WIN_W / 2 - 150, lx1 = WIN_W / 2 - 60, rx0 = WIN_W / 2 + 60, rx1 = WIN_W / 2 + 150;
    immutable fShade = mean(fast, lx0, lx1), fLit = mean(fast, rx0, rx1);
    immutable gShade = mean(full, lx0, lx1), gLit = mean(full, rx0, rx1);
    writefln("  one tap: shaded %.1f lit %.1f; full lookup: shaded %.1f lit %.1f", fShade, fLit, gShade, gLit);
    bool ok = expect(fLit > fShade + 8 && gLit > gShade + 8, "what blocks the sun darkens the back light (control)");
    ok &= expect(abs(fLit - gLit) < 0.08f * gLit && abs(fShade - gShade) < 0.08f * gLit + 2,
                 "one tap stays within 8% of the full lookup");
    return ok;
}

/// GPU cost of decals: none, a street (skid trails and bullet holes), a burnout
