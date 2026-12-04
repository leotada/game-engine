/// Antialiasing, post pass inputs, and auto-exposure render checks.
module demo.render_checks.post_aa;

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

/// high-contrast detail texture on the right.
private struct AaScores {
    float stairs;  // RMS deviation (px) of the edge from a straight line
    float detail;  // mean neighbor contrast of the texture
}

bool checkAa(ref App app) {
    import std.math : PI, sqrt;
    auto rig = QuadRig.create(app);
    scope(exit) rig.destroy();
    MaterialParams mp;
    mp.flags = MaterialFlags.unlit;
    auto white = Texture.solid(app.gpu, 220, 220, 220);
    scope(exit) white.destroy();
    auto px = new ubyte[64 * 64 * 4];
    uint rng = 0x9E3779B9;
    foreach (i; 0 .. 64 * 64) {
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
        px[i * 4 .. i * 4 + 4] = (rng & 0x100) ? 190 : 40;
        px[i * 4 + 3] = 255;
    }
    auto noise = Texture.fromPixels(app.gpu, px, 64, 64);
    scope(exit) noise.destroy();
    auto linear = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.clamp);
    scope(exit) linear.destroy();
    auto edgeMat = Material.create(app.gpu, rig.scene.materialLayout(), rig.sampler, white, mp, null, null, null, null);
    scope(exit) edgeMat.destroy();
    auto texMat = Material.create(app.gpu, rig.scene.materialLayout(), linear, noise, mp, null, null, null, null);
    scope(exit) texMat.destroy();

    AaScores run(string name, AaMode mode, float sharpness) {
        auto post = neutralPost();
        post.aaMode = mode;
        post.sharpness = sharpness;
        app.renderer.postSettings() = post;
        auto s = capture(app, name, (ref FrameContext f) {
            rig.scene.begin(rig.camera);
            rig.scene.drawMatrix(rig.quad, edgeMat, Mat4.translation(-3.5f, 0, 5) * Mat4.rotationY(0.07f)
                                 * Mat4.scaling(5.0f, 1, 10), Color4.white);
            rig.scene.draw(rig.quad, texMat, Vec3(3.4f, 0, 0), Vec3(4.0f, 1, 4.0f));
            rig.scene.end(f);
        });
        AaScores r = AaScores(1e9f, 0);
        if (!s.valid) return r;
        // Edge position per column from coverage, then a least-squares line.
        double sx = 0, sy = 0, sxx = 0, sxy = 0;
        uint n;
        float[] pos;
        foreach (x; 60 .. 220) {
            float cov = 0;
            foreach (y; s.h / 2 - 60 .. s.h / 2 + 60) cov += s.luma(x, y) / 220.0f;
            pos ~= cov;
            sx += x; sy += cov; sxx += cast(double) x * x; sxy += x * cov;
            n++;
        }
        immutable slope = (n * sxy - sx * sy) / (n * sxx - sx * sx);
        immutable icept = (sy - slope * sx) / n;
        double acc = 0;
        foreach (i, c; pos) { immutable d = c - (icept + slope * (60 + i)); acc += d * d; }
        r.stairs = cast(float) sqrt(acc / n);
        double det = 0;
        uint dn;
        foreach (y; s.h / 2 - 60 .. s.h / 2 + 60) foreach (x; s.w / 2 + 100 .. s.w / 2 + 220) {
            det += abs(s.luma(x, y) - s.luma(x + 1, y)) + abs(s.luma(x, y) - s.luma(x, y + 1));
            dn += 2;
        }
        r.detail = cast(float)(det / dn);
        writefln("  %-14s stairs %.3f px, texture contrast %.2f", name, r.stairs, r.detail);
        return r;
    }

    immutable off = run("aa_off", AaMode.off, 0);
    immutable old = run("aa_fxaa", AaMode.fxaa, 0);
    immutable hq = run("aa_fxaaQuality", AaMode.fxaaQuality, 0);
    immutable sharp = run("aa_fxaaQ_cas", AaMode.fxaaQuality, 0.6f);
    immutable offSharp = run("aa_off_cas", AaMode.off, 0.6f);
    immutable oldSharp = run("aa_fxaa_cas", AaMode.fxaa, 0.6f);
    immutable smaa = run("aa_smaa", AaMode.smaa, 0);
    immutable cmaa2 = run("aa_cmaa2", AaMode.cmaa2, 0);
    immutable smaaSharp = run("aa_smaa_cas", AaMode.smaa, 0.6f);
    immutable cmaa2Sharp = run("aa_cmaa2_cas", AaMode.cmaa2, 0.6f);

    // Coverage of straight edges at several angles against the exact value.
    float coverageError(AaMode mode) {
        import std.math : cos, sin, tan;
        auto post = neutralPost();
        post.aaMode = mode;
        app.renderer.postSettings() = post;
        double err = 0;
        uint n;
        foreach (a; [0.03f, 0.11f, 0.24f, 0.4f, 0.6f, 0.785f, 1.0f, 1.35f, 1.53f]) {
            auto s = capture(app, "aa_angle", (ref FrameContext f) {
                rig.scene.begin(rig.camera);
                rig.scene.drawMatrix(rig.quad, edgeMat, Mat4.rotationY(a) * Mat4.translation(0, 0, 10)
                                     * Mat4.scaling(40.0f, 1, 20), Color4.white);
                rig.scene.end(f);
            });
            if (!s.valid) return 1e9f;
            // Edge through the center; signed distance grows to the lit side.
            immutable nx = sin(a), ny = cos(a);
            foreach (y; s.h / 2 - 100 .. s.h / 2 + 100) foreach (x; s.w / 2 - 100 .. s.w / 2 + 100) {
                float cov = 0;
                foreach (sy; 0 .. 8) foreach (sx; 0 .. 8) {
                    immutable px = x + (sx + 0.5f) / 8 - s.w * 0.5f, py = y + (sy + 0.5f) / 8 - s.h * 0.5f;
                    if (px * nx + py * ny > 0) cov += 1.0f / 64;
                }
                immutable near = cov > 0 && cov < 1;
                if (!near && s.luma(x, y) != 0 && s.luma(x, y) < 219) { /* blur outside the edge counts */ }
                else if (!near) continue;
                import std.math : pow;
                immutable got = pow(s.luma(x, y) / 220.0f, 2.2f);
                err += (got - cov) * (got - cov);
                n++;
            }
        }
        immutable r = cast(float) sqrt(err / n);
        writefln("  %-14s coverage error %.3f", mode, r);
        return r;
    }
    immutable covOff = coverageError(AaMode.off), covFxaa = coverageError(AaMode.fxaa),
        covHq = coverageError(AaMode.fxaaQuality), covSmaa = coverageError(AaMode.smaa),
        covCmaa2 = coverageError(AaMode.cmaa2);
    foreach (i, mode; [AaMode.off, AaMode.fxaa, AaMode.fxaaQuality, AaMode.smaa, AaMode.cmaa2]) {
        foreach (sh; [0.0f, 0.6f]) {
            auto post = neutralPost();
            post.aaMode = mode;
            post.sharpness = sh;
            app.renderer.postSettings() = post;
            string[5] names = ["off", "fxaa", "fxaaQuality", "smaa", "cmaa2"];
            timeZones(app, names[i] ~ (sh > 0 ? " + sharpening" : ""), ["gpu.post.", "post."], (ref FrameContext f) {
                rig.scene.begin(rig.camera);
                rig.scene.draw(rig.quad, texMat, Vec3(0, 0, 0), Vec3(20, 1, 12));
                rig.scene.end(f);
            });
        }
    }

    bool ok = expect(hq.stairs < old.stairs && hq.stairs < off.stairs * 0.6f, "fewer stair steps than FXAA");
    ok &= expect(hq.detail > old.detail, "textures are sharper than FXAA");
    ok &= expect(sharp.detail > hq.detail * 1.05f && sharp.stairs < old.stairs, "sharpening after quality FXAA");
    ok &= expect(offSharp.detail > off.detail && oldSharp.detail > old.detail, "sharpening after any AA mode");
    ok &= expect(smaa.stairs < off.stairs * 0.5f && smaa.stairs < old.stairs, "SMAA removes stair steps");
    ok &= expect(cmaa2.stairs < off.stairs * 0.5f && cmaa2.stairs < old.stairs, "CMAA2 removes stair steps");
    ok &= expect(smaa.detail > old.detail && cmaa2.detail > old.detail, "SMAA and CMAA2 keep more texture than FXAA");
    ok &= expect(covSmaa < covOff * 0.6f && covSmaa < covFxaa, "SMAA coverage is closer to the exact value");
    ok &= expect(covCmaa2 < covOff * 0.6f && covCmaa2 < covFxaa, "CMAA2 coverage is closer to the exact value");
    ok &= expect(smaaSharp.detail > smaa.detail && cmaa2Sharp.detail > cmaa2.detail
                 && smaaSharp.stairs < off.stairs * 0.6f && cmaa2Sharp.stairs < off.stairs * 0.6f,
                 "sharpening after SMAA and CMAA2");
    return ok;
}

/// Alpha mask: a striped quad floats over a lit ground. Stripes must be cut in
/// the color image and in the cast shadow, on the dynamic, static and

/// geometry, named targets at reduced resolution, every stage.
bool checkPassInputs(ref App app) {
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
    auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    mat.renderState = RenderState(BlendMode.opaque, true, true, false);
    // Camera 10 above a floor at y = 0, looking down; a slope on the right
    // rises 45 degrees along +X from x = 1.
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 60.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    immutable slope = Mat4.translation(2, 1, 0) * Mat4.rotationZ(0.78539816f) * Mat4.scaling(2.8284271f, 1, 4);
    void draw(ref FrameContext f) {
        scene.begin(cam);
        scene.setTime(0.5f);
        scene.draw(quad, mat, Vec3(0, 0, 0), Vec3(6, 1, 6));
        scene.drawMatrix(quad, mat, slope, Color4.white);
        scene.end(f);
    }
    import std.math : tan;
    // Pixel of a world point.
    uint[2] at(float x, float y, float z) {
        immutable k = (WIN_H * 0.5f) / (tan(0.45f) * (10 - y));
        return [cast(uint)(WIN_W * 0.5f + x * k), cast(uint)(WIN_H * 0.5f + z * k)];
    }
    bool near(ref Shot s, uint[2] p, int r, int g, int b, int tol) {
        immutable okay = abs(s.at(p[0], p[1], 0) - r) <= tol && abs(s.at(p[0], p[1], 1) - g) <= tol
            && abs(s.at(p[0], p[1], 2) - b) <= tol;
        if (!okay) writefln("    at %s: %s %s %s, expected %s %s %s", p, s.at(p[0], p[1], 0), s.at(p[0], p[1], 1),
                            s.at(p[0], p[1], 2), r, g, b);
        return okay;
    }
    bool ok = true;
    auto floor_ = at(-1.5f, 0, 1), onSlope = at(2, 1, -0.5f), sky = [WIN_W - 4, 4u];
    uint[2] skyP = [sky[0], sky[1]];

    // World position / 8 + 0.5, then world normal, then depth, camera and planes.
    static immutable string[3] shaders = [
        "@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
            let p = scenePixel(uv);
            if (sceneDepthAt(p) >= 1.0) { return vec4<f32>(0.0, 0.0, 0.0, 1.0); }
            return vec4<f32>(sceneWorldPosition(p) / 8.0 + 0.5, 1.0); }",
        "@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
            let p = scenePixel(uv);
            if (sceneDepthAt(p) >= 1.0) { return vec4<f32>(0.0, 0.0, 0.0, 1.0); }
            return vec4<f32>(sceneWorldNormal(p) * 0.5 + 0.5, 1.0); }",
        "@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
            return vec4<f32>(sceneLinearDepth(sceneDepth(uv)) / 60.0, sceneCamera.position.y / 20.0,
                             sceneCamera.position.w * sceneCamera.planes.z, 1.0); }"];
    foreach (stage; [PostStage.afterTonemap, PostStage.afterUi]) {
        immutable label = stage == PostStage.afterUi ? "afterUi " : "afterTonemap ";
        foreach (i, src; shaders) {
            PostPassDesc d;
            d.wgsl = src;
            d.stage = stage;
            d.sceneInputs = true;
            immutable id = app.renderer.addPostPass(d);
            ok &= expect(id != 0, label ~ "pass compiles");
            auto s = capture(app, "passinputs", &draw);
            app.renderer.removePostPass(id);
            if (!s.valid) return expect(false, "frame captured");
            if (i == 0) {
                ok &= expect(near(s, floor_, 80, 128, 159, 2), label ~ "world position of the floor");
                ok &= expect(near(s, onSlope, 191, 159, 112, 2), label ~ "world position of the slope");
                ok &= expect(near(s, skyP, 0, 0, 0, 0), label ~ "empty depth is 1");
            } else if (i == 1) {
                ok &= expect(near(s, floor_, 128, 255, 128, 2), label ~ "normal of the floor");
                ok &= expect(near(s, onSlope, 37, 218, 128, 3), label ~ "normal of the slope");
            } else {
                ok &= expect(near(s, floor_, 42, 128, 128, 1), label ~ "linear depth, camera position, time");
                ok &= expect(near(s, onSlope, 38, 128, 128, 1), label ~ "linear depth of the slope");
            }
        }
    }

    // Scene inside a panel (editor): same world positions at the panel's pixels.
    {
        PostPassDesc v;
        v.wgsl = shaders[0];
        v.sceneInputs = true;
        immutable vid = app.renderer.addPostPass(v);
        auto panel = capture(app, "passinputs_viewport", (ref FrameContext f) {
            f.setViewport(100, 60, 320, 240, WIN_W, WIN_H);
            draw(f);
        });
        app.renderer.removePostPass(vid);
        immutable uint[2] pf = [100 + floor_[0] / 2, 60 + floor_[1] / 2];
        ok &= expect(panel.valid && near(panel, pf, 80, 128, 159, 3), "world position inside a viewport panel");
    }

    // Named targets: half-resolution pass, quarter-resolution pass reading it, composite.
    PostPassDesc a;
    a.wgsl = "@fragment fn fs_main(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
        let full = vec2<f32>(textureDimensions(sceneDepthTex));
        return vec4<f32>(pos.x / full.x, 0.25, 0.0, 1.0); }";
    a.sceneInputs = true;
    a.stage = PostStage.beforeTonemap;
    a.output = "half";
    a.scale = 2;
    PostPassDesc b;
    b.wgsl = "@fragment fn fs_main(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
        let d = vec2<f32>(textureDimensions(input0));
        let h = textureLoad(input0, vec2<i32>(pos.xy) * 2, 0);
        return vec4<f32>(d.x / 1000.0, h.x, h.y, 1.0); }";
    b.stage = PostStage.beforeTonemap;
    b.inputs[0] = "half";
    b.output = "quarter";
    b.scale = 4;
    b.format = WGPUTextureFormat.rgba8Unorm;
    PostPassDesc c;
    c.wgsl = "@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
        return vec4<f32>(textureLoad(input1, vec2<i32>(uv * vec2<f32>(textureDimensions(input1))), 0).rg,
                         textureSampleLevel(srcTex, srcSamp, uv, 0.0).b * 0.0 + textureLoad(input0, vec2<i32>(0), 0).g, 1.0); }";
    c.inputs[0] = "half";
    c.inputs[1] = "quarter";
    ok &= expect(app.renderer.addPostPass(b) == 0, "reading a target before its writer is refused");
    immutable ia = app.renderer.addPostPass(a), ib = app.renderer.addPostPass(b), ic = app.renderer.addPostPass(c);
    ok &= expect(ia && ib && ic, "named target passes compile");
    auto s = capture(app, "passinputs_targets", &draw);
    if (!s.valid) return expect(false, "frame captured");
    immutable uint[2] mid = [WIN_W / 2 + 1, WIN_H / 2];
    // half width 320 -> 0.32; x at half resolution over full width -> 0.25; constant 0.25.
    ok &= expect(near(s, mid, 82, 64, 64, 2), "reduced-resolution targets are chained");
    // Only named-output passes in a stage: the picture must be untouched.
    app.renderer.removePostPass(ic);
    auto plain = capture(app, "passinputs_named_only", &draw);
    PostPassDesc d;
    d.wgsl = a.wgsl;
    d.sceneInputs = true;
    d.output = "unused";
    immutable id = app.renderer.addPostPass(d);
    auto named = capture(app, "passinputs_named_only2", &draw);
    app.renderer.removePostPass(id);
    app.renderer.removePostPass(ib);
    app.renderer.removePostPass(ia);
    auto none = capture(app, "passinputs_none", &draw);
    ok &= expect(plain.px == none.px && named.px == none.px, "passes with a named output leave the picture alone");
    // Order survives removal: a pass added after a removal still runs last.
    immutable p1 = app.renderer.addPostPass("@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> { return vec4<f32>(1.0, 0.0, 0.0, 1.0); }");
    immutable p2 = app.renderer.addPostPass("@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> { return vec4<f32>(0.0, 1.0, 0.0, 1.0); }");
    app.renderer.removePostPass(p1);
    immutable p3 = app.renderer.addPostPass("@fragment fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> { return vec4<f32>(0.0, 0.0, 1.0, 1.0); }");
    auto order = capture(app, "passinputs_order", &draw);
    ok &= expect(near(order, mid, 0, 0, 255, 0), "passes run in insertion order after a removal");
    app.renderer.removePostPass(p2);
    app.renderer.removePostPass(p3);
    return ok;
}

/// GTAO: analytic occlusion beside a wall, ambient only, participating

/// ignores outliers; the color table is exact on identity and on known colors.
bool checkExposure(ref App app) {
    import engine.assets.cube_lut : CubeLut;
    import std.math : exp, log2, pow;
    auto rig = QuadRig.create(app);
    scope(exit) rig.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    scope(exit) app.renderer.postSettings() = PostSettings.init;
    scope(exit) app.renderer.clearColorLut();
    MaterialParams mp;
    mp.baseColor = [1, 1, 1];
    mp.flags = MaterialFlags.unlit;
    auto mat = Material.create(app.gpu, rig.scene.materialLayout(), rig.sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    float level = 1;
    bool spot;
    void draw(ref FrameContext f) {
        rig.scene.begin(rig.camera);
        rig.scene.draw(rig.quad, mat, Vec3(0, 0, 0), Vec3(40, 1, 40), Color4(level, level, level, 1));
        // A lamp over 3% of the view.
        if (spot) rig.scene.draw(rig.quad, mat, Vec3(0, 0.01f, 0), Vec3(2, 1, 2), Color4(60, 60, 60, 1));
        rig.scene.end(f);
    }
    if (bench) {
        app.renderer.postSettings().autoExposure.enabled = true;
        timeZones(app, "auto exposure", ["gpu.post.autoExposure", "post.autoExposure", "gpu.post.tonemap"], &draw);
        auto lut = CubeLut.identity(33);
        app.renderer.setColorLut(lut);
        timeZones(app, "auto exposure + table", ["gpu.post.autoExposure", "gpu.post.tonemap"], &draw);
        app.renderer.postSettings().autoExposure.enabled = false;
        timeZones(app, "table", ["gpu.post.tonemap"], &draw);
        app.renderer.clearColorLut();
        timeZones(app, "off", ["gpu.post.tonemap"], &draw);
        return true;
    }
    bool ok = true;
    float linear(ref Shot s) { return pow(s.at(s.w / 8, s.h / 8, 1) / 255.0f, 2.2f); }
    auto settings = () @trusted { return &app.renderer.postSettings(); }();
    level = 0.3f;
    auto off = capture(app, "exposure_off", &draw);
    if (!off.valid) return expect(false, "frame captured");

    // Uniform images land on the key.
    settings.autoExposure.enabled = true;
    settings.autoExposure.fixedDt = 1 / 60.0f;
    settings.autoExposure.minExposure = 0.001f;
    settings.autoExposure.maxExposure = 1000;
    foreach (l; [0.01f, 0.3f, 1.0f, 20.0f]) {
        level = l;
        app.renderer.resetAutoExposure();
        auto s = capture(app, "exposure_on", &draw, 0);
        writefln("    level %.2f -> %.4f", l, linear(s));
        ok &= expect(abs(linear(s) - 0.18f) < 0.18f * 0.03f, "a uniform image lands on the key in one frame after a reset");
    }
    // Limits.
    settings.autoExposure.maxExposure = 2;
    level = 0.02f;
    app.renderer.resetAutoExposure();
    auto clamped = capture(app, "exposure_clamp", &draw, 0);
    ok &= expect(abs(linear(clamped) - 0.04f) < 0.004f, "the exposure limit holds");
    settings.autoExposure.maxExposure = 1000;
    // Outliers.
    level = 0.3f;
    spot = true;
    app.renderer.resetAutoExposure();
    auto outlier = capture(app, "exposure_spot", &draw, 0);
    writefln("    with a lamp in view %.4f", linear(outlier));
    ok &= expect(abs(linear(outlier) - 0.18f) < 0.18f * 0.05f, "a small bright object does not move the exposure");
    spot = false;
    // Adaptation: log2 exposure follows 1 - exp(-t * speed).
    foreach (toBright; [true, false]) {
        immutable from = toBright ? 0.1f : 0.8f, to = toBright ? 0.8f : 0.1f;
        settings.autoExposure.adaptToBright = 3;
        settings.autoExposure.adaptToDark = 1;
        level = from;
        app.renderer.resetAutoExposure();
        capture(app, "exposure_from", &draw, 0);
        level = to;
        auto s = capture(app, "exposure_adapt", &draw, 29); // 30 frames = 0.5 s
        immutable speed = toBright ? 3.0f : 1.0f;
        immutable start = log2(0.18f / from), goal = log2(0.18f / to);
        immutable want = to * pow(2.0f, goal + (start - goal) * exp(-0.5f * speed));
        immutable float shown = want > 1 ? 1 : want;
        writefln("    %s after 0.5 s: %.4f, exact %.4f", toBright ? "to bright" : "to dark", linear(s), shown);
        ok &= expect(abs(linear(s) - shown) < shown * 0.05f, toBright ? "adapts to bright at its speed" : "adapts to dark at its speed");
    }
    settings.autoExposure.enabled = false;
    level = 0.3f;
    auto offAgain = capture(app, "exposure_off_again", &draw);
    ok &= expect(offAgain.px == off.px, "off returns the same image");

    // Color table.
    auto lut = CubeLut.identity(17);
    app.renderer.setColorLut(lut);
    uint worst;
    foreach (l; [0.0f, 0.02f, 0.3f, 0.7f, 1.0f]) {
        level = l;
        settings.lutStrength = 0;
        auto a = capture(app, "lut_none", &draw, 0);
        settings.lutStrength = 1;
        auto b = capture(app, "lut_identity", &draw, 0);
        foreach (c; 0 .. 3) {
            immutable d = abs(a.at(50, 50, c) - b.at(50, 50, c));
            if (d > worst) worst = d;
        }
    }
    ok &= expect(worst <= 1, "the identity table keeps every level within 1/255");
    // Swap red and blue, darken green.
    foreach (i; 0 .. lut.rgb.length / 3) {
        immutable r = lut.rgb[i * 3];
        lut.rgb[i * 3] = lut.rgb[i * 3 + 2];
        lut.rgb[i * 3 + 1] *= 0.5f;
        lut.rgb[i * 3 + 2] = r;
    }
    app.renderer.setColorLut(lut);
    mp.baseColor = [0.9f, 0.4f, 0.1f];
    mat.updateParams(app.gpu, mp);
    level = 1;
    settings.lutStrength = 0;
    auto plain = capture(app, "lut_plain", &draw);
    settings.lutStrength = 1;
    auto swapped = capture(app, "lut_swapped", &draw);
    writefln("    plain %s swapped %s", plain.px[0 .. 3], swapped.px[0 .. 3]);
    ok &= expect(abs(swapped.at(50, 50, 0) - plain.at(50, 50, 2)) <= 1 && abs(swapped.at(50, 50, 2) - plain.at(50, 50, 0)) <= 1
                 && abs(swapped.at(50, 50, 1) - plain.at(50, 50, 1) / 2) <= 1, "the table maps the display colors");
    settings.lutStrength = 0.5f;
    auto half = capture(app, "lut_half", &draw);
    ok &= expect(abs(half.at(50, 50, 0) - (plain.at(50, 50, 0) + swapped.at(50, 50, 0)) / 2) <= 1, "strength blends");
    settings.lutStrength = 1;
    foreach (aa; [AaMode.off, AaMode.smaa]) {
        settings.aaMode = aa;
        auto s = capture(app, "lut_aa", &draw);
        ok &= expect(abs(s.at(50, 50, 0) - swapped.at(50, 50, 0)) <= 1, "works with the AA chain");
    }
    settings.aaMode = AaMode.legacy;
    app.renderer.clearColorLut();
    auto cleared = capture(app, "lut_cleared", &draw);
    ok &= expect(cleared.px == plain.px, "clearing the table returns the same image");
    return ok;
}

