/// GTAO and volumetric light render checks.
module demo.render_checks.post_effects;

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

/// materials, scene alpha restored, resolution and viewport.
bool checkAo(ref App app) {
    import std.algorithm.comparison : max;
    import std.math : atan, cos, pow;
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
    Material make(RenderState st, uint flags) {
        MaterialParams mp;
        mp.baseColor = [0.8f, 0.8f, 0.8f];
        mp.specularRoughness = 1;
        mp.alphaCutoff = 0.5f;
        mp.flags = flags;
        auto m = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
        m.renderState = st;
        return m;
    }
    auto opaque = make(RenderState(BlendMode.opaque), 0);
    scope(exit) opaque.destroy();
    auto masked = make(RenderState(BlendMode.alpha, true, false, true), 0);
    scope(exit) masked.destroy();
    auto blended = make(RenderState.init, 0);
    scope(exit) blended.destroy();
    auto unlit = make(RenderState(BlendMode.opaque), MaterialFlags.unlit);
    scope(exit) unlit.destroy();
    auto ssrMat = make(RenderState(BlendMode.opaque), MaterialFlags.ssr);
    scope(exit) ssrMat.destroy();
    Material* boxMat = &opaque;
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    AoSettings ao;
    ao.enabled = true;
    ao.radius = 2.5f;
    ao.quality = AoQuality.ultra;
    Shot shoot(string name, bool on, ref Material floor_, float ibl, bool sun, bool box = true) {
        app.renderer.ambientOcclusion() = on ? ao : AoSettings.init;
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = sun;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 1.0f;
            lights.dir.castShadows = false;
            scene.setIblIntensity(ibl);
            scene.begin(cam);
            scene.draw(quad, floor_, Vec3(0, 0, 0), Vec3(9, 1, 9));
            if (box) scene.draw(cube, *boxMat, Vec3(2.5f, 0.125f, 0), Vec3(3, 0.25f, 9));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    // Mean linear value of the floor at distance `d` from the wall (x = 1).
    float lin(ref Shot s, float d) {
        import std.math : tan;
        immutable k = (WIN_H * 0.5f) / (tan(0.45f) * 10);
        immutable x = cast(uint)(WIN_W * 0.5f + (1 - d) * k);
        float sum = 0;
        foreach (y; WIN_H / 2 - 16 .. WIN_H / 2 + 16) sum += pow(s.at(x, y, 1) / 255.0f, 2.2f);
        return sum / 32;
    }
    bool ok = true;
    static immutable float[4] dist = [0.12f, 0.25f, 0.5f, 1.0f];
    immutable float bright = 2.0f;
    auto off = shoot("ao_off", false, opaque, bright, false);
    if (!off.valid) return expect(false, "frame captured");
    float[4] expected;
    foreach (i, d; dist) expected[i] = 1 - (1 - cos(atan(0.25f / d))) * 0.5f;
    // Reference sampling converges to the analytic value. The presets sample
    // sparsely (the wall is 1/10 of the radius here): they may only
    // underestimate, and less with each quality level.
    float[4] measure(string label) {
        auto on = shoot("ao_" ~ label, true, opaque, bright, false);
        float[4] got;
        foreach (i, d; dist) got[i] = lin(on, d) / lin(off, d);
        writefln("    %s: %s, analytic %s", label, got, expected);
        return got;
    }
    ao.slices = 32;
    ao.steps = 64;
    immutable reference = measure("reference");
    float refWorst = 0;
    foreach (i; 0 .. 4) refWorst = max(refWorst, abs(reference[i] - expected[i]));
    ok &= expect(refWorst < 0.02f, "reference sampling matches the analytic value");
    ao.slices = ao.steps = 0;
    foreach (half; [false, true]) {
        ao.halfResolution = half;
        float last = 2;
        foreach (q; [AoQuality.low, AoQuality.medium, AoQuality.high, AoQuality.ultra]) {
            ao.quality = q;
            import std.conv : text;
            immutable got = measure(text(q, half ? " half" : ""));
            bool fine = got[0] < last && got[0] < 0.95f;
            foreach (i; 0 .. 4) fine &= got[i] > expected[i] - 0.02f;
            foreach (i; 1 .. 4) fine &= got[i] >= got[i - 1];
            ok &= expect(fine, "preset approaches the reference from above");
            last = got[0];
        }
    }
    ao.halfResolution = false;
    ao.quality = AoQuality.medium;

    // Flat floor: no self occlusion, from above and at a grazing angle.
    foreach (grazing; [false, true]) {
        immutable saved = cam;
        if (grazing) {
            cam.up = Vec3(0, 1, 0);
            cam.lookAt(Vec3(0, 0.6f, 4.4f), Vec3(0, 0.3f, 0));
        }
        auto a = shoot("ao_flat_off", false, opaque, bright, false, false);
        auto b = shoot("ao_flat_on", true, opaque, bright, false, false);
        int worst = 0;
        foreach (i; 0 .. a.px.length) worst = max(worst, abs(a.px[i] - b.px[i]));
        writefln("    flat floor%s: max difference %s", grazing ? " grazing" : "", worst);
        ok &= expect(worst <= 2, "no self occlusion on a flat floor");
        cam = saved;
    }

    // Direct light is untouched; mixed light loses exactly the ambient part.
    auto dOff = shoot("ao_direct_off", false, opaque, 0, true);
    auto dOn = shoot("ao_direct_on", true, opaque, 0, true);
    ok &= expect(dOff.px == dOn.px, "direct light is not darkened");
    auto aOn = shoot("ao_amb_on", true, opaque, 1, false);
    auto mOn = shoot("ao_mix_on", true, opaque, 1, true);
    float worstMix = 0;
    foreach (d; dist) worstMix = max(worstMix, abs(lin(mOn, d) - lin(dOff, d) - lin(aOn, d)));
    ok &= expect(worstMix < 0.01f, "mixed light loses only the ambient part");

    // Who takes part.
    bool darkened(ref Material m) {
        auto a = shoot("ao_mat_off", false, m, bright, false);
        auto b = shoot("ao_mat_on", true, m, bright, false);
        return lin(b, 0.12f) < lin(a, 0.12f) * 0.9f;
    }
    ok &= expect(darkened(masked), "masked materials take part");
    ok &= expect(!darkened(blended), "the default blend state does not take part");
    ok &= expect(!darkened(unlit), "unlit materials do not take part");
    ao.treatDefaultBlendAsOpaque = true;
    ok &= expect(darkened(blended), "treatDefaultBlendAsOpaque adds the default blend state");
    ao.treatDefaultBlendAsOpaque = false;
    // SSR materials are drawn after the opaque snapshot: a prepass puts them in the occlusion.
    ok &= expect(darkened(ssrMat), "SSR materials are darkened");
    () @trusted { boxMat = &ssrMat; }();
    ok &= expect(darkened(opaque), "SSR materials occlude");
    ao.ssrMaterials = false;
    ok &= expect(!darkened(opaque), "ssrMaterials = false: SSR materials do not occlude");
    () @trusted { boxMat = &opaque; }();
    ok &= expect(!darkened(ssrMat), "ssrMaterials = false: SSR materials are not darkened");
    ao.ssrMaterials = true;

    // Static buffers, CPU and GPU culled: same as the dynamic draw.
    auto dynOn = shoot("ao_dyn", true, opaque, bright, false);
    immutable mediumRef = lin(dynOn, 0.25f) / lin(off, 0.25f);
    foreach (gpu; [false, true]) {
        StaticBuildOptions o;
        o.gpuCull = gpu;
        auto meshes = new TexMesh*[2];
        auto mats = new Material*[1];
        () @trusted { meshes[0] = &quad; meshes[1] = &cube; mats[0] = &opaque; }();
        auto descs = new StaticInstanceDesc[2];
        descs[0].model = Mat4.scaling(9, 1, 9);
        descs[1].model = Mat4.translation(2.5f, 0.125f, 0) * Mat4.scaling(3, 0.25f, 9);
        descs[1].mesh = 1;
        auto sib = StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
        scope(exit) sib.destroy();
        Shot st(bool on) {
            app.renderer.ambientOcclusion() = on ? ao : AoSettings.init;
            return capture(app, "ao_static", (ref FrameContext f) {
                lights.clear();
                lights.dirEnabled = false;
                scene.setIblIntensity(bright);
                scene.begin(cam);
                scene.submitStatic(sib);
                scene.renderShadows(f, lights);
                scene.end(f);
            });
        }
        auto a = st(false), b = st(true);
        ok &= expect(abs(lin(b, 0.25f) / lin(a, 0.25f) - mediumRef) < 0.02f, gpu ? "GPU-culled static" : "static");
    }

    // Scene alpha ends at 1 wherever something was drawn.
    PostPassDesc d;
    d.wgsl = "@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
        let a = textureSampleLevel(srcTex, srcSamp, uv, 0.0).a;
        return vec4<f32>(vec3<f32>(select(0.0, 1.0, abs(a - 1.0) < 1e-4)), 1.0); }";
    d.stage = PostStage.beforeTonemap;
    immutable id = app.renderer.addPostPass(d);
    auto alpha = shoot("ao_alpha", true, opaque, bright, false);
    app.renderer.removePostPass(id);
    bool allOne = true;
    foreach (v; alpha.px) allOne &= v == 255;
    ok &= expect(allOne, "scene alpha is restored");

    // Panel: same occlusion inside, nothing outside.
    Shot panel(bool on) {
        app.renderer.ambientOcclusion() = on ? ao : AoSettings.init;
        return capture(app, "ao_panel", (ref FrameContext f) {
            f.setViewport(100, 60, 320, 240, WIN_W, WIN_H);
            lights.clear();
            lights.dirEnabled = false;
            scene.setIblIntensity(bright);
            scene.begin(cam);
            scene.draw(quad, opaque, Vec3(0, 0, 0), Vec3(9, 1, 9));
            scene.draw(cube, opaque, Vec3(2.5f, 0.125f, 0), Vec3(3, 0.25f, 9));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    {
        import std.math : tan;
        auto a = panel(false), b = panel(true);
        immutable x = cast(uint)(100 + 160 + 0.5f * 120 / (tan(0.45f) * 10));
        immutable r = pow(b.at(x, 180, 1) / cast(float) a.at(x, 180, 1), 2.2f);
        ok &= expect(abs(r - expected[2]) < 0.04f, "occlusion inside a viewport panel");
        bool same = true;
        foreach (y; 0 .. b.h)
            foreach (px; 0 .. b.w)
                if (px < 100 || px >= 420 || y < 60 || y >= 300) same &= a.at(px, y, 1) == b.at(px, y, 1);
        ok &= expect(same, "pixels outside the panel are unchanged");
    }
    if (bench) {
        foreach (half; [false, true])
            foreach (q; [AoQuality.low, AoQuality.medium, AoQuality.high, AoQuality.ultra]) {
                ao.quality = q;
                ao.halfResolution = half;
                ao.radius = 1.0f;
                app.renderer.ambientOcclusion() = ao;
                timeZones(app, "GTAO", ["gpu.gtao", "scene.gtao"], (ref FrameContext f) {
                    scene.begin(cam);
                    scene.draw(quad, opaque, Vec3(0, 0, 0), Vec3(9, 1, 9));
                    scene.draw(cube, opaque, Vec3(2.5f, 0.125f, 0), Vec3(3, 0.25f, 9));
                    scene.end(f);
                });
            }
    }
    return ok;
}

/// Specular antialiasing: a bumpy plane seen from afar must keep the mean
/// brightness of the same plane seen up close, and a curved surface with

/// visible jitter, no halo around foreground objects, off = same image.
bool checkVolumetric(ref App app) {
    import engine.gpu.volumetric : VolumetricQuality, VolumetricSettings;
    import std.math : exp, PI, pow, sqrt, tan;
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto cube = TexMesh.cube(app.gpu);
    scope(exit) cube.destroy();
    MaterialParams mp;
    mp.baseColor = [0, 0, 0];
    mp.specularWeight = 0;
    auto black = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) black.destroy();
    black.renderState.blend = BlendMode.opaque;
    app.renderer.postSettings() = neutralPost();
    scope(exit) app.renderer.volumetrics() = VolumetricSettings.init;
    LightList lights;
    scope(exit) lights.release();
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.1f, 200.0f);
    cam.lookAt(Vec3(0, 0, 0), Vec3(0, 0, -1));
    enum E = 8.0f;

    struct Setup {
        bool sun, blocker, nearBox, spot, spotBlocker, point;
    }
    Shot shoot(string name, VolumetricSettings v, Setup u) {
        app.renderer.volumetrics() = v;
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = u.sun;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.color = Vec3(1, 1, 1);
            lights.dir.intensity = E;
            lights.dir.castShadows = u.blocker;
            lights.dir.cascades.maxDistance = 60;
            if (u.spot) {
                GpuSpotLight sl;
                sl.position = Vec3(0, 5, -15);
                sl.direction = Vec3(0, -1, 0);
                sl.range = 20;
                sl.intensity = 300;
                sl.innerConeDeg = 14;
                sl.outerConeDeg = 16;
                sl.castShadows = true;
                lights.addSpot(sl);
            }
            if (u.point) {
                GpuPointLight pl;
                pl.position = Vec3(0, 0, -15);
                pl.range = 6;
                pl.intensity = 300;
                lights.addPoint(pl);
            }
            scene.setIblIntensity(0);
            scene.begin(cam);
            // A roof over the right half of the view.
            if (u.blocker) scene.drawMatrix(cube, black, Mat4.translation(30, 20, -30) * Mat4.scaling(60, 1, 100), Color4.white);
            if (u.nearBox) scene.drawMatrix(cube, black, Mat4.translation(0, 0, -10.5f) * Mat4.scaling(3, 3, 1), Color4.white);
            if (u.spotBlocker) scene.drawMatrix(cube, black, Mat4.translation(0, 1.5f, -15) * Mat4.scaling(6, 0.2f, 6), Color4.white);
            scene.renderShadows(f, lights);
            scene.end(f);
        }, 2, Color4(0, 0, 0, 1));
    }
    float linear(ref Shot s, uint x, uint y) { return pow(s.luma(x, y) / 255.0f, 2.2f); }
    float mean(ref Shot s, int cx, int cy, int r) {
        double sum = 0;
        uint n;
        foreach (y; cy - r .. cy + r) foreach (x; cx - r .. cx + r) { sum += linear(s, x, y); n++; }
        return cast(float)(sum / n);
    }
    // Largest difference inside a square (jitter that the blur left).
    float spread(ref Shot s, int cx, int cy, int r) {
        float lo = 255, hi = 0;
        foreach (y; cy - r .. cy + r) foreach (x; cx - r .. cx + r) {
            immutable l = s.luma(x, y);
            if (l < lo) lo = l;
            if (l > hi) hi = l;
        }
        return hi - lo;
    }
    if (bench) {
        Vec3[64] at;
        foreach (i, ref a; at) a = Vec3((i % 8 - 4.0f) * 5, (i / 8 % 4) * 2.0f - 3, -10 - (i / 8) * 8.0f);
        foreach (withLocals; [false, true]) foreach (quarter; [false, true])
            foreach (q; [VolumetricQuality.low, VolumetricQuality.medium, VolumetricQuality.high, VolumetricQuality.ultra]) {
                VolumetricSettings v;
                v.enabled = true;
                v.quality = q;
                v.quarterResolution = quarter;
                app.renderer.volumetrics() = v;
                import std.conv : to;
                timeZones(app, (withLocals ? "sun + 64 lights " : "sun ") ~ (quarter ? "quarter " : "half ") ~ q.to!string,
                          ["gpu.volumetric", "scene.volumetric"], (ref FrameContext f) {
                    lights.clear();
                    lights.dirEnabled = true;
                    lights.dir.direction = Vec3(0.3f, 1, 0.2f).normalized();
                    lights.dir.castShadows = true;
                    lights.dir.cascades.maxDistance = 100;
                    if (withLocals) foreach (i, a; at) {
                        if (i % 2) {
                            GpuPointLight pl;
                            pl.position = a;
                            pl.range = 8;
                            lights.addPoint(pl);
                        } else {
                            GpuSpotLight sl;
                            sl.position = a;
                            sl.direction = Vec3(0, -1, 0);
                            sl.range = 10;
                            lights.addSpot(sl);
                        }
                    }
                    scene.begin(cam);
                    scene.drawMatrix(cube, black, Mat4.translation(0, -5, -50) * Mat4.scaling(100, 1, 100), Color4.white);
                    foreach (i; 0 .. 20)
                        scene.drawMatrix(cube, black, Mat4.translation((i % 5 - 2.0f) * 6, -2, -12 - (i / 5) * 12.0f) * Mat4.scaling(2, 6, 2), Color4.white);
                    scene.renderShadows(f, lights);
                    scene.end(f);
                });
            }
        return true;
    }

    bool ok = true;
    VolumetricSettings v;
    v.enabled = true;
    v.density = 0.03f;
    v.anisotropy = 0;
    v.maxDistance = 40;
    Setup sunOnly;
    sunOnly.sun = true;
    float expected(float distance) { return E / (4 * PI) * (1 - exp(-0.03f * distance)); }
    immutable cx = WIN_W / 2, cy = WIN_H / 2;
    foreach (quarter; [false, true]) {
        v.quarterResolution = quarter;
        immutable tag = quarter ? "quarter: " : "half: ";
        auto sky = shoot("vol_sky", v, sunOnly);
        if (!sky.valid) return expect(false, "frame captured");
        immutable a = mean(sky, cx, cy, 20), want = expected(40);
        writefln("    %sopen air %.4f, exact %.4f, spread %.1f", tag, a, want, spread(sky, cx, cy, 40));
        ok &= expect(abs(a - want) < want * 0.04f, tag ~ "open air matches the exact integral");
        ok &= expect(spread(sky, cx, cy, 40) <= 3, tag ~ "no visible jitter in open air");

        Setup box = sunOnly;
        box.nearBox = true;
        auto b = shoot("vol_box", v, box);
        // Box front face at z = -10: 3x3 units.
        immutable k = (WIN_H * 0.5f) / tan(0.45f) / 10.0f;
        immutable edge = cast(int)(1.5f * k);
        immutable inside = mean(b, cx, cy, 10), wantBox = expected(10);
        writefln("    %sbox %.4f, exact %.4f", tag, inside, wantBox);
        ok &= expect(abs(inside - wantBox) < wantBox * 0.06f, tag ~ "surfaces stop the light at their depth");
        // Halo: rows crossing the silhouette, compared with both sides.
        float inErr = 0, outErr = 0;
        foreach (dy; [-20, 0, 20]) {
            foreach (d; 2 .. 8) {
                immutable i = abs(b.luma(cx + edge - d, cy + dy) - b.luma(cx, cy + dy));
                immutable o = abs(b.luma(cx + edge + d, cy + dy) - b.luma(cx + edge + 40, cy + dy));
                if (i > inErr) inErr = i;
                if (o > outErr) outErr = o;
            }
        }
        writefln("    %ssilhouette error inside %.0f outside %.0f", tag, inErr, outErr);
        ok &= expect(inErr <= 4 && outErr <= 4, tag ~ "no halo at silhouettes");

        Setup roof = sunOnly;
        roof.blocker = true;
        auto r = shoot("vol_roof", v, roof);
        immutable litSide = mean(r, cx / 2, cy, 15), darkSide = mean(r, cx + cx / 2, cy, 15);
        writefln("    %sunder the open sky %.4f, under the roof %.4f", tag, litSide, darkSide);
        ok &= expect(litSide > want * 0.8f && darkSide < want * 0.1f, tag ~ "the roof shadows the air");
        ok &= expect(spread(r, cx / 2, cy, 25) <= 5, tag ~ "no visible jitter beside the shadow");

        Setup spot;
        spot.spot = true;
        auto c = shoot("vol_spot", v, spot);
        // At z = -15: cone half width at 4 units below the light is 1.1.
        immutable ks = (WIN_H * 0.5f) / tan(0.45f) / 15.0f;
        immutable inCone = mean(c, cx, cy - cast(int)(1 * ks), 4), outCone = mean(c, cx + cast(int)(3.5f * ks), cy - cast(int)(1 * ks), 4);
        spot.spotBlocker = true;
        auto cb = shoot("vol_spot_shadow", v, spot);
        immutable above = mean(cb, cx, cy - cast(int)(3 * ks), 4), below = mean(cb, cx, cy + cast(int)(1 * ks), 4);
        immutable belowLit = mean(c, cx, cy + cast(int)(1 * ks), 4);
        writefln("    %sspot cone %.4f beside %.5f; blocked: above %.4f below %.5f (open %.4f)", tag, inCone, outCone, above, below, belowLit);
        ok &= expect(inCone > 0.01f && outCone < inCone * 0.02f, tag ~ "the spot draws a cone");
        ok &= expect(above > 0.01f && below < belowLit * 0.1f, tag ~ "the spot cone is shadowed");
        Setup point;
        point.point = true;
        auto pt = shoot("vol_point", v, point);
        immutable core_ = mean(pt, cx, cy, 4), rim = mean(pt, cx + cast(int)(4 * ks), cy, 4), outside = mean(pt, cx + cast(int)(6.8f * ks), cy, 4);
        writefln("    %spoint core %.4f, 4 units away %.4f, outside the range %.5f", tag, core_, rim, outside);
        ok &= expect(core_ > rim && rim > outside && outside < 0.0005f, tag ~ "the point light glows within its range");
    }
    // Attenuation and off.
    v.quarterResolution = false;
    v.attenuate = true;
    Setup none;
    MaterialParams em;
    em.baseColor = [0, 0, 0];
    em.emissionColor = [1, 1, 1];
    em.emissionLuminance = 0.8f;
    auto glow = Material.create(app.gpu, scene.materialLayout(), sampler, white, em, null, null, null, null);
    scope(exit) glow.destroy();
    glow.renderState.blend = BlendMode.opaque;
    Shot wall(string name, VolumetricSettings vs) {
        app.renderer.volumetrics() = vs;
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            scene.begin(cam);
            scene.drawMatrix(cube, glow, Mat4.translation(0, 0, -20.5f) * Mat4.scaling(60, 60, 1), Color4.white);
            scene.renderShadows(f, lights);
            scene.end(f);
        }, 2, Color4(0, 0, 0, 1));
    }
    auto off = wall("vol_off", VolumetricSettings.init);
    auto on = wall("vol_attenuate", v);
    v.attenuate = false;
    auto additive = wall("vol_additive", v);
    immutable ratio = mean(on, cx, cy, 10) / mean(off, cx, cy, 10);
    writefln("    transmittance %.3f, exact %.3f", ratio, exp(-0.03f * 20));
    ok &= expect(abs(ratio - exp(-0.03f * 20)) < 0.02f, "attenuation matches the exact transmittance");
    ok &= expect(abs(mean(additive, cx, cy, 10) - mean(off, cx, cy, 10)) < 0.003f, "without lights or attenuation nothing changes");
    return ok;
}

/// Auto exposure brings a uniform image to the key, adapts at the set speed and
