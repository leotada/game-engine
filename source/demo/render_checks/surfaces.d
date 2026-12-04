/// Thin geometry and anti-tiling render checks.
module demo.render_checks.surfaces;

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

/// light whatever the angle, and wide geometry is untouched.
bool checkThin(ref App app) {
    import std.math : cos, PI, pow, sin, tan;
    auto scene = Scene3DTextured.create(app.gpu, 256, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto post = neutralPost();
    post.outputTransfer = OutputTransfer.srgb;
    app.renderer.postSettings() = post;

    // Unit-radius tube along X, length 2.
    enum SIDES = 24;
    TexVert[] tv;
    uint[] idx;
    foreach (i; 0 .. SIDES + 1) {
        immutable float a = 2 * PI * i / SIDES, y = cos(a), z = sin(a);
        tv ~= TexVert([-1, y, z], [0, y, z], [0, 0]);
        tv ~= TexVert([1, y, z], [0, y, z], [1, 0]);
    }
    foreach (i; 0 .. SIDES) {
        immutable uint o = i * 2;
        idx ~= [o, o + 2, o + 1, o + 1, o + 2, o + 3];
    }
    auto tube = TexMesh.fromData(app.gpu, tv, idx);
    scope(exit) tube.destroy();

    enum DIST = 100.0f, FOV = 0.9f;
    Camera cam = Camera.create(FOV, WIN_W, WIN_H, 1, 300);
    cam.lookAt(Vec3(0, 0, DIST), Vec3(0, 0, 0));
    immutable float pixel = 2 * DIST * tan(FOV / 2) / WIN_H; // world size of a pixel at the wires
    Material make(float radius, uint flags, bool alpha, bool ds) {
        MaterialParams mp;
        mp.flags = MaterialFlags.unlit | flags;
        mp.thinRadius = radius;
        auto m = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
        m.renderState = RenderState(alpha ? BlendMode.alpha : BlendMode.opaque, !alpha, ds);
        return m;
    }
    Shot render(string name, ref Material m, float radius, float angle, float shift) {
        return capture(app, name, (ref FrameContext f) {
            scene.begin(cam);
            scene.drawMatrix(tube, m, Mat4.translation(shift * pixel * -sin(angle), shift * pixel * cos(angle), 0)
                * Mat4.rotationZ(angle) * Mat4.scaling(30, radius, radius), Color4(1, 1, 1, 1));
            scene.end(f);
        });
    }
    static float linear(ubyte v) {
        immutable float c = v / 255.0f;
        return c <= 0.04045f ? c / 12.92f : ((c + 0.055f) / 1.055f) ^^ 2.4f;
    }
    static double light(ref Shot s) {
        double t = 0;
        for (size_t i = 0; i < s.px.length; i += 4) t += linear(s.px[i]);
        return t;
    }
    bool ok = true;
    immutable float lengthPx = 60 / pixel;
    foreach (width; [0.25f, 0.6f]) {
        immutable radius = width * pixel / 2;
        auto plain = make(radius, 0, false, false), thin = make(radius, MaterialFlags.thin, false, false),
            soft = make(radius, MaterialFlags.thin, true, false);
        scope(exit) { plain.destroy(); thin.destroy(); soft.destroy(); }
        // Light of each wire over angles and sub-pixel shifts, against its real coverage.
        // At 45 degrees a one-pixel band holds one or two pixels per 1.41: up to 41% off.
        float worstPlain = 0, worstThin = 0, worstSoft = 0, diagonal = 0;
        uint gaps = 0, plainGaps = 0, columns = 0;
        foreach (angle; [0.0f, 0.03f, 0.4f, 0.785f, 1.2f, 1.5707f]) foreach (shift; [0.1f, 0.3f, 0.6f, 0.8f]) {
            auto a = render("thin_plain", plain, radius, angle, shift), b = render("thin_dither", thin, radius, angle, shift),
                c = render("thin_alpha", soft, radius, angle, shift);
            immutable want = width * lengthPx;
            float rel(ref Shot s) { return abs(cast(float)(light(s) / want) - 1); }
            if (rel(a) > worstPlain) worstPlain = rel(a);
            if (angle == 0.785f) {
                diagonal = rel(b) > diagonal ? rel(b) : diagonal;
                diagonal = rel(c) > diagonal ? rel(c) : diagonal;
            } else {
                if (rel(b) > worstThin) worstThin = rel(b);
                if (rel(c) > worstSoft) worstSoft = rel(c);
            }
            if (angle == 0.03f) foreach (x; c.w / 2 - 80 .. c.w / 2 + 80) {
                bool hit = false, plainHit = false;
                foreach (y; 0 .. c.h) {
                    if (c.at(x, y, 0) > 0) hit = true;
                    if (a.at(x, y, 0) > 0) plainHit = true;
                }
                columns++;
                if (!hit) gaps++;
                if (!plainHit) plainGaps++;
            }
        }
        writefln("  wire %.2f px wide, worst light error: plain %.2f, thin %.2f, thin with alpha %.2f, at 45 degrees %.2f; gaps: plain %s, thin with alpha %s of %s columns",
            width, worstPlain, worstThin, worstSoft, diagonal, plainGaps, gaps, columns);
        ok &= expect(worstThin < 0.1f, "dithered wires keep their light");
        ok &= expect(worstSoft < 0.05f && gaps == 0, "blended wires keep their light without gaps");
        ok &= expect(diagonal < 0.45f, "the diagonal stays within the pixel lattice");
        ok &= expect(worstPlain > 0.3f && plainGaps > columns / 4, "plain wires break up");
    }
    // Wider than a pixel: same image with and without the flag.
    immutable radius = 3 * pixel;
    auto plain = make(radius, 0, false, false), thin = make(radius, MaterialFlags.thin, false, false);
    scope(exit) { plain.destroy(); thin.destroy(); }
    auto a = render("thin_wide_plain", plain, radius, 0.4f, 0.3f), b = render("thin_wide", thin, radius, 0.4f, 0.3f);
    ok &= expect(a.valid && a.px == b.px, "geometry wider than a pixel is untouched");

    // Cost: 4000 wires.
    foreach (flag; [0u, cast(uint) MaterialFlags.thin]) {
        auto m = make(0.1f * pixel, flag, false, false);
        scope(exit) m.destroy();
        timeZones(app, flag ? "4000 wires, thin" : "4000 wires, plain", ["gpu.scene.opaque.batches"], (ref FrameContext f) {
            scene.begin(cam);
            foreach (i; 0 .. 4000)
                scene.drawMatrix(tube, m, Mat4.translation(0, (i % 800) * 0.1f - 40, (i / 800) * -2.0f)
                    * Mat4.scaling(60, 0.1f * pixel, 0.1f * pixel), Color4(1, 1, 1, 1));
            scene.end(f);
        });
    }
    return ok;
}

/// Hex-tiling (`MaterialFlags.antiTiling`): a texture repeated 40 times across a plane loses its
/// period and keeps its brightness; a normal map baked from the same heights still lights the bumps
/// that are seen (each read's normal is rotated back into the mesh's tangent frame).
bool checkAntiTiling(ref App app) {
    import std.math : sqrt;
    import engine.graphics.texmesh : TexMesh;
    Scene3DTextured scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    app.renderer.postSettings() = neutralPost();
    enum float REPEAT = 40;
    auto v = new TexTanVert[4];
    v[] = [
        TexTanVert([-0.5f, 0, -0.5f], [0, 1, 0], [0, 0], [1, 0, 0, 1]),
        TexTanVert([0.5f, 0, -0.5f], [0, 1, 0], [REPEAT, 0], [1, 0, 0, 1]),
        TexTanVert([0.5f, 0, 0.5f], [0, 1, 0], [REPEAT, REPEAT], [1, 0, 0, 1]),
        TexTanVert([-0.5f, 0, 0.5f], [0, 1, 0], [0, REPEAT], [1, 0, 0, 1]),
    ];
    auto idx = new ushort[6];
    idx[] = [0, 2, 1, 0, 3, 2];
    auto plane = TexMesh.fromData(app.gpu, v[], idx[]);
    scope(exit) plane.destroy();
    auto smp = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) smp.destroy();

    // Blotchy 64² pattern (smoothed white noise from an LCG), sRGB, mipmapped.
    enum uint N = 64;
    auto raw = new float[N * N];
    uint seed = 12345;
    foreach (ref r; raw) {
        seed = seed * 1664525u + 1013904223u;
        r = (seed >> 8) / 16777216.0f;
    }
    auto hgt = new float[N * N];
    auto pix = new ubyte[N * N * 4];
    foreach (y; 0 .. N) foreach (x; 0 .. N) {
        float acc = 0;
        foreach (dy; -2 .. 3) foreach (dx; -2 .. 3)
            acc += raw[((y + dy + N) % N) * N + (x + dx + N) % N];
        hgt[y * N + x] = acc / 25;
        immutable c = cast(ubyte)(40 + acc / 25 * 180);
        pix[(y * N + x) * 4 .. (y * N + x) * 4 + 4] = [c, c, c, 255];
    }
    auto pattern = Texture.fromPixels(app.gpu, pix, N, N, TextureDesc.mippedSrgb());
    scope(exit) pattern.destroy();
    // Normals of the same heights in the MikkTSpace frame (+X along +U, +Y along -V).
    auto npx = new ubyte[N * N * 4];
    foreach (y; 0 .. N) foreach (x; 0 .. N) {
        enum float K = 6;
        immutable du = (hgt[y * N + (x + 1) % N] - hgt[y * N + (x + N - 1) % N]) * K;
        immutable dv = (hgt[((y + 1) % N) * N + x] - hgt[((y + N - 1) % N) * N + x]) * K;
        immutable len = sqrt(du * du + dv * dv + 1);
        ubyte enc(float c) { return cast(ubyte)((c / len * 0.5f + 0.5f) * 255 + 0.5f); }
        npx[(y * N + x) * 4 .. (y * N + x) * 4 + 4] = [enc(-du), enc(dv), enc(1), 255];
    }
    TextureDesc nd;
    nd.generateMips = true;
    nd.normalMap = true;
    auto tilt = Texture.fromPixels(app.gpu, npx, N, N, nd);
    scope(exit) tilt.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 100.0f);
    cam.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    Shot shoot(string name, ref Texture albedo, bool lit, uint flags, float rotation) {
        Texture* normal = lit ? (() @trusted => &tilt)() : null;
        MaterialParams mp;
        mp.flags = flags | (normal !is null ? MaterialFlags.normal : MaterialFlags.unlit);
        mp.antiTilingRotation = rotation;
        mp.specularWeight = 0;
        auto m = Material.create(app.gpu, scene.materialLayout(), smp, albedo, mp, null, normal, null, null);
        scope(exit) m.destroy();
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = normal !is null;
            lights.dir.direction = Vec3(1, 1, 0).normalized();
            lights.dir.intensity = 2.0f;
            lights.dir.castShadows = false;
            scene.begin(cam);
            scene.draw(plane, m, Vec3(0, 0, 0), Vec3(40, 1, 40));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }

    auto off = shoot("antitile_off", pattern, false, 0, 1);
    auto on = shoot("antitile_on", pattern, false, MaterialFlags.antiTiling, 1);
    auto shifted = shoot("antitile_offsets", pattern, false, MaterialFlags.antiTiling, 0);
    if (!off.valid || !on.valid || !shifted.valid) return expect(false, "frame captured");

    // Correlation of the central region with itself moved `dx` pixels to the right.
    immutable x0 = off.w / 4, x1 = off.w / 2, y0 = off.h / 4, y1 = off.h * 3 / 4;
    float mean(ref Shot s) {
        double t = 0;
        foreach (y; y0 .. y1) foreach (x; x0 .. x1) t += s.luma(x, y);
        return cast(float)(t / ((x1 - x0) * (y1 - y0)));
    }
    float corr(ref Shot s, uint dx) {
        immutable m = mean(s);
        double ab = 0, aa = 0, bb = 0;
        foreach (y; y0 .. y1) foreach (x; x0 .. x1) {
            immutable a = s.luma(x, y) - m, b = s.luma(x + dx, y) - m;
            ab += a * b; aa += a * a; bb += b * b;
        }
        return cast(float)(ab / sqrt(aa * bb + 1e-9));
    }
    uint period = 0;
    float best = -1;
    foreach (dx; 6 .. off.w / 4) {
        immutable c = corr(off, dx);
        if (c > best) { best = c; period = dx; }
    }
    immutable cOn = corr(on, period), cShift = corr(shifted, period);
    immutable mOff = mean(off), mOn = mean(on), mShift = mean(shifted);
    writefln("  period %s px: correlation off %.2f, hex %.2f, offsets only %.2f; mean %.1f / %.1f / %.1f",
             period, best, cOn, cShift, mOff, mOn, mShift);
    bool ok = expect(best > 0.8f, "the plain texture repeats");
    ok &= expect(cOn < 0.35f, "hex-tiling breaks the period");
    ok &= expect(cShift < 0.45f, "offsets alone break the period");
    ok &= expect(abs(mOn - mOff) < mOff * 0.05f && abs(mShift - mOff) < mOff * 0.05f, "brightness is kept");

    // Light from +X: the lit image follows the slope along X of the heights on screen (the unlit
    // pattern of the same material). A normal rotated the wrong way averages that out.
    float slopeMatch(ref Shot pattern, ref Shot lit) {
        immutable lm = mean(lit);
        double ab = 0, aa = 0, bb = 0;
        foreach (y; y0 .. y1) foreach (x; x0 .. x1) {
            immutable a = pattern.luma(x + 1, y) - pattern.luma(x - 1, y), b = lit.luma(x, y) - lm;
            ab += a * b; aa += a * a; bb += b * b;
        }
        return cast(float)(ab / sqrt(aa * bb + 1e-9));
    }
    auto litOff = shoot("antitile_normal_off", white, true, 0, 1);
    auto litOn = shoot("antitile_normal_on", white, true, MaterialFlags.antiTiling, 1);
    if (!litOff.valid || !litOn.valid) return expect(false, "frame captured");
    immutable sOff = slopeMatch(off, litOff), sOn = slopeMatch(on, litOn);
    writefln("  lighting follows the visible slope: plain %.2f, hex %.2f", sOff, sOn);
    ok &= expect(sOff < -0.5f, "the normal map lights the slopes (plain)");
    ok &= expect(sOn < sOff * 0.75f, "hex-tiling keeps the normals of each rotated read");

    // Two copies of a 4 m quad, 5 m apart: the same picture unless each shifts its UV.
    auto tile = TexMesh.quad(app.gpu);
    scope(exit) tile.destroy();
    float twinDiff(string name, uint flags) {
        MaterialParams mp;
        mp.flags = MaterialFlags.unlit | flags;
        auto m = Material.create(app.gpu, scene.materialLayout(), smp, pattern, mp, null, null, null, null);
        scope(exit) m.destroy();
        auto sh = capture(app, name, (ref FrameContext f) {
            scene.begin(cam);
            scene.draw(tile, m, Vec3(-2.5f, 0, 0), Vec3(4, 1, 4));
            scene.draw(tile, m, Vec3(2.5f, 0, 0), Vec3(4, 1, 4));
            scene.end(f);
        });
        if (!sh.valid) return -1;
        import std.math : tan;
        immutable k = (sh.h * 0.5f) / (tan(0.45f) * 10.0f);
        immutable shift = cast(int)(5.0f * k + 0.5f);
        double d = 0;
        uint n = 0;
        foreach (y; cast(uint)(sh.h / 2 - k) .. cast(uint)(sh.h / 2 + k))
            foreach (x; cast(uint)(sh.w / 2 - 3.5f * k) .. cast(uint)(sh.w / 2 - 1.5f * k)) {
                d += abs(sh.luma(x, y) - sh.luma(x + shift, y));
                ++n;
            }
        return cast(float)(d / n);
    }
    immutable same = twinDiff("antitile_twins", 0), moved = twinDiff("antitile_twins_offset", MaterialFlags.objectUvOffset);
    writefln("  copies of a mesh: mean difference %.2f without offset, %.2f with", same, moved);
    ok &= expect(same >= 0 && same < 2 && moved > 6, "each copy starts its texture elsewhere");
    return ok;
}

/// Stars are round: every isolated bright blob must be compact (no voxel
