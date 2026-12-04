/// PBR, unlit, sRGB, specular AA, and vertex color render checks.
module demo.render_checks.pbr;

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

/// Unlit linear 0.5 through the linear tone mapper is `255 * 0.5^(1/2.2)`.
bool checkUnlit(ref App app) {
    auto rig = QuadRig.create(app);
    scope(exit) rig.destroy();
    app.renderer.postSettings() = neutralPost();
    auto tex = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) tex.destroy();
    MaterialParams mp;
    mp.baseColor = [0.5f, 0.5f, 0.5f];
    mp.flags = MaterialFlags.unlit;
    auto mat = Material.create(app.gpu, rig.scene.materialLayout(), rig.sampler, tex, mp, null, null, null, null);
    scope(exit) mat.destroy();
    auto s = capture(app, "unlit", (ref FrameContext f) {
        rig.scene.begin(rig.camera);
        rig.scene.draw(rig.quad, mat, Vec3(0, 0, 0), Vec3(40, 1, 40));
        rig.scene.end(f);
    });
    if (!s.valid) return expect(false, "frame captured");
    immutable v = s.at(s.w / 2, s.h / 2, 0);
    writefln("  center = %s (expected 186)", v);
    return expect(abs(v - 186) <= 1, "unlit 0.5 is gamma encoded on output");
}

/// An unlit sRGB texture through the linear tone mapper returns its own codes,
/// for `Texture` and for minified mips (averaged in linear light).
bool checkSrgb(ref App app) {
    auto rig = QuadRig.create(app);
    scope(exit) rig.destroy();
    bool ok = true;

    ubyte render(string name, ref Texture tex, OutputTransfer transfer, float size) {
        auto post = neutralPost();
        post.outputTransfer = transfer;
        app.renderer.postSettings() = post;
        MaterialParams mp;
        mp.flags = MaterialFlags.unlit;
        auto smp = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
        scope(exit) smp.destroy();
        auto mat = Material.create(app.gpu, rig.scene.materialLayout(), smp, tex, mp, null, null, null, null);
        scope(exit) mat.destroy();
        auto s = capture(app, name, (ref FrameContext f) {
            rig.scene.begin(rig.camera);
            rig.scene.draw(rig.quad, mat, Vec3(0, 0, 0), Vec3(size, 1, size));
            rig.scene.end(f);
        });
        return s.valid ? s.at(s.w / 2, s.h / 2, 0) : 0;
    }

    foreach (code; [cast(ubyte) 10, cast(ubyte) 64, cast(ubyte) 128, cast(ubyte) 200, cast(ubyte) 250]) {
        auto px = new ubyte[4];
        px[] = code;
        px[3] = 255;
        TextureDesc d;
        d.srgb = true;
        auto tex = Texture.fromPixels(app.gpu, px, 1, 1, d);
        scope(exit) tex.destroy();
        immutable exact = render("srgb_exact", tex, OutputTransfer.srgb, 40);
        immutable gamma = render("srgb_gamma", tex, OutputTransfer.gamma22, 40);
        writefln("  code %s: srgb transfer %s, gamma22 %s", code, exact, gamma);
        ok &= expect(abs(exact - code) <= 1, "sRGB transfer returns the texture code");
        if (code == 128) ok &= expect(abs(gamma - code) <= 1, "gamma22 returns grey 128");
    }

    // Black/white checker seen through the last mips: half the light = code 188.
    auto checker = new ubyte[64 * 64 * 4];
    foreach (y; 0 .. 64) foreach (x; 0 .. 64) {
        immutable v = cast(ubyte)(((x ^ y) & 1) ? 255 : 0);
        checker[(y * 64 + x) * 4 .. (y * 64 + x) * 4 + 4] = [v, v, v, 255];
    }
    auto mipped = Texture.fromPixels(app.gpu, checker, 64, 64, TextureDesc.mippedSrgb());
    scope(exit) mipped.destroy();
    immutable m = render("srgb_mips", mipped, OutputTransfer.srgb, 0.3f);
    writefln("  minified checker %s (expected 188)", m);
    ok &= expect(abs(m - 188) <= 2, "mips are averaged in linear light");
    return ok;
}

/// Scene for the AA check: a near-horizontal edge on the left and a

/// `geometricSpecularAa` must not shimmer.
bool checkSpecularAa(ref App app) {
    import std.math : cos, PI, pow, sin, sqrt;
    import std.random : Random, uniform;
    import engine.graphics.specular_aa : specularAaTexture;
    auto scene = Scene3DTextured.create(app.gpu, 16, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();
    enum N = 256;
    auto px = new ubyte[N * N * 4];
    auto rng = Random(11);
    // Smooth bumps about 4 texels wide.
    float[64][64] hmap;
    foreach (ref row; hmap) foreach (ref v; row) v = uniform(-1.0f, 1.0f, rng);
    float height(uint x, uint y) {
        immutable fx = x / 4.0f, fy = y / 4.0f;
        immutable x0 = cast(uint) fx, y0 = cast(uint) fy;
        immutable tx = fx - x0, ty = fy - y0;
        float h(uint a, uint b) { return hmap[b % 64][a % 64]; }
        return (h(x0, y0) * (1 - tx) + h(x0 + 1, y0) * tx) * (1 - ty)
            + (h(x0, y0 + 1) * (1 - tx) + h(x0 + 1, y0 + 1) * tx) * ty;
    }
    foreach (y; 0 .. N) foreach (x; 0 .. N) {
        immutable dx = (height((x + 1) % N, y) - height(x, y)) * 0.6f, dy = (height(x, (y + 1) % N) - height(x, y)) * 0.6f;
        immutable l = sqrt(dx * dx + dy * dy + 1);
        immutable float[3] n = [-dx / l, -dy / l, 1 / l];
        foreach (c; 0 .. 3) px[(y * N + x) * 4 + c] = cast(ubyte)((n[c] * 0.5f + 0.5f) * 255 + 0.5f);
        px[(y * N + x) * 4 + 3] = 255;
    }
    auto normal = Texture.fromPixels(app.gpu, px, N, N, TextureDesc.mippedNormal());
    scope(exit) normal.destroy();
    enum ROUGH = 0.25f;
    auto baked = specularAaTexture(app.gpu, null, 0, 0, px, N, N, ROUGH);
    scope(exit) baked.destroy();
    MaterialParams mp;
    mp.baseColor = [0.0f, 0.0f, 0.0f];
    mp.specularRoughness = ROUGH;
    mp.flags = MaterialFlags.normal;
    auto plain = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, () @trusted { return &normal; }(), null, null);
    scope(exit) plain.destroy();
    mp.specularRoughness = 1;
    mp.flags |= MaterialFlags.metallicRoughness;
    auto aa = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, () @trusted { return &baked; }(), () @trusted { return &normal; }(), null, null);
    scope(exit) aa.destroy();
    LightList lights;
    scope(exit) lights.release();
    // Orthographic-like view: the camera backs off and narrows the field of view.
    float mean(string name, ref Material m, float quadPixels, float tilt) {
        import std.math : atan;
        Camera cam = Camera.create(2 * atan(4.0f * WIN_H / quadPixels / 2 / 200), WIN_W, WIN_H, 100, 300);
        cam.lookAt(Vec3(0, 200, 0), Vec3(0, 0, 0));
        cam.up = Vec3(0, 0, -1);
        auto s = capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(tilt, 1, 0).normalized();
            lights.dir.intensity = 0.35f;
            lights.dir.castShadows = false;
            scene.setIblIntensity(0);
            scene.begin(cam);
            scene.draw(quad, m, Vec3(0, 0, 0), Vec3(4, 1, 4));
            scene.renderShadows(f, lights);
            scene.end(f);
        });
        if (!s.valid) return -1;
        immutable half = cast(int)(quadPixels / 2) - 2;
        double sum = 0;
        uint n;
        foreach (y; s.h / 2 - half .. s.h / 2 + half) foreach (x; s.w / 2 - half .. s.w / 2 + half) {
            sum += pow(s.at(x, y, 1) / 255.0f, 2.2f);
            n++;
        }
        return cast(float)(sum / n);
    }
    bool ok = true;
    // GGX is not closed under this convolution, so one angle can be off by a
    // third: sum the error over several light angles.
    static immutable float[5] tilts = [0.0f, 0.1f, 0.2f, 0.3f, 0.45f];
    foreach (q; [32.0f, 16.0f]) {
        float errPlain = 0, errAa = 0, total = 0;
        foreach (t; tilts) {
            immutable r = mean("saa_near", plain, 256 * 1.7f, t), a = mean("saa_plain", plain, q, t),
                b = mean("saa_aa", aa, q, t);
            writefln("    %3.0f px, tilt %.2f: plain %.3f, specular AA %.3f, reference %.3f", q, t, a, b, r);
            errPlain += abs(a - r);
            errAa += abs(b - r);
            total += r;
        }
        writefln("    %3.0f px: relative error plain %.2f, specular AA %.2f", q, errPlain / total, errAa / total);
        ok &= expect(errAa < errPlain * 0.4f, "baked roughness keeps the distant brightness");
    }

    // A sphere a few pixels wide sliding by fractions of a pixel: its specular
    // highlight must change less with the flag.
    auto ball = lodSphere(app, 64, 32);
    scope(exit) ball.destroy();
    mp = MaterialParams.init;
    mp.baseColor = [0.0f, 0.0f, 0.0f];
    mp.specularRoughness = 0.15f;
    auto shiny = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) shiny.destroy();
    mp.flags = MaterialFlags.geometricSpecularAa;
    auto calm = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) calm.destroy();
    float flicker(ref Material m) {
        Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 100);
        cam.lookAt(Vec3(0, 20, 0), Vec3(0, 0, 0));
        cam.up = Vec3(0, 0, -1);
        double[16] total;
        double avg = 0;
        foreach (i; 0 .. 16) {
            auto s = capture(app, "saa_ball", (ref FrameContext f) {
                lights.clear();
                lights.dirEnabled = true;
                lights.dir.direction = Vec3(0.4f, 1, 0.3f).normalized();
                lights.dir.intensity = 0.05f;
                lights.dir.castShadows = false;
                scene.setIblIntensity(0);
                scene.begin(cam);
                scene.draw(ball, m, Vec3(i * 0.007f, 0, i * 0.011f), Vec3(0.18f, 0.18f, 0.18f));
                scene.renderShadows(f, lights);
                scene.end(f);
            });
            double t = 0;
            foreach (y; WIN_H / 2 - 20 .. WIN_H / 2 + 20) foreach (x; WIN_W / 2 - 20 .. WIN_W / 2 + 20)
                t += pow(s.at(x, y, 1) / 255.0f, 2.2f);
            total[i] = t;
            avg += t / 16;
        }
        double var = 0;
        foreach (t; total) var += (t - avg) * (t - avg) / 16;
        return cast(float)(sqrt(var) / avg);
    }
    immutable fPlain = flicker(shiny), fCalm = flicker(calm);
    writefln("    highlight flicker: plain %.3f, geometric specular AA %.3f", fPlain, fCalm);
    ok &= expect(fCalm < fPlain * 0.5f, "geometricSpecularAa steadies small highlights");
    return ok;
}

/// Vertex colors on dynamic, tangent, skinned, surface-shader and static (CPU
/// and GPU) draws; meshes without colors next to them keep their look.
bool checkVertexColor(ref App app) {
    auto scene = Scene3DTextured.create(app.gpu, 64, false);
    scope(exit) scene.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    app.renderer.postSettings() = neutralPost();

    // Unit quad on XZ: red on -X, blue on +X, alpha 1 on -Z, 0 on +Z.
    TexVert[] tv;
    TexTanVert[] ttv;
    SkinnedVertex[] sv;
    ubyte[4][] colors;
    foreach (i; 0 .. 4) {
        immutable float u = (i == 1 || i == 2) ? 1 : 0, w = i >= 2 ? 1 : 0;
        tv ~= TexVert([u - 0.5f, 0, w - 0.5f], [0, 1, 0], [u, w]);
        ttv ~= TexTanVert([u - 0.5f, 0, w - 0.5f], [0, 1, 0], [u, w], [1, 0, 0, 1]);
        SkinnedVertex v;
        v.position = [u - 0.5f, 0, w - 0.5f];
        v.uv = [u, w];
        sv ~= v;
        colors ~= [cast(ubyte)(u > 0 ? 0 : 255), ubyte(0), cast(ubyte)(u > 0 ? 255 : 0), cast(ubyte)(w > 0 ? 0 : 255)];
    }
    auto idx = [0u, 2, 1, 0, 3, 2];
    auto plain = TexMesh.fromData(app.gpu, tv, idx);
    scope(exit) plain.destroy();
    auto colored = TexMesh.fromData(app.gpu, tv, idx);
    scope(exit) colored.destroy();
    colored.setVertexColors(app.gpu, colors);
    auto tangent = TexMesh.fromData(app.gpu, ttv, idx);
    scope(exit) tangent.destroy();
    tangent.setVertexColors(app.gpu, colors);
    auto plainTangent = TexMesh.fromData(app.gpu, ttv, idx);
    scope(exit) plainTangent.destroy();
    auto skinned = SkinnedMesh.fromData(app.gpu, sv, idx);
    scope(exit) skinned.destroy();
    skinned.setVertexColors(app.gpu, colors);
    auto plainSkinned = SkinnedMesh.fromData(app.gpu, sv, idx);
    scope(exit) plainSkinned.destroy();
    // Characters without COLOR_0 pass an empty list: it must be a no-op, not an assert.
    plain.setVertexColors(app.gpu, null);
    plainSkinned.setVertexColors(app.gpu, null);
    assert(!plain.hasVertexColors && !plainSkinned.hasVertexColors);

    enum kSurface = `
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut {
    var o = base;
    // Show the color as emission: the hook sees the vertex color, white without one.
    o.emission = in.vertexColor.rgb * 0.2;
    o.baseColor = vec3<f32>(0.0);
    return o;
}
`;
    immutable shader = scene.createSurfaceShader(kSurface);
    if (shader == 0) return expect(false, "surface shader compiles");
    MaterialParams mp;
    mp.baseColor = [1, 1, 1];
    mp.specularWeight = 0;
    auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) mat.destroy();
    mat.renderState.blend = BlendMode.opaque;
    auto surf = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) surf.destroy();
    surf.renderState.blend = BlendMode.opaque;
    surf.surfaceShader = shader;
    auto masked = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) masked.destroy();
    masked.renderState = RenderState(BlendMode.opaque, true, true, true);
    auto blended = Material.create(app.gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
    scope(exit) blended.destroy();

    auto meshes = new TexMesh*[4];
    auto mats = new Material*[2];
    () @trusted {
        meshes[0] = &plain; meshes[1] = &colored; meshes[2] = &tangent; meshes[3] = &plainTangent;
        mats[0] = &mat; mats[1] = &surf;
    }();
    auto descs = new StaticInstanceDesc[8];
    foreach (i, ref d; descs) {
        d.mesh = cast(uint)(i % 4);
        d.material = cast(uint)(i / 4);
        d.model = Mat4.translation(-10.5f + i * 3, 0, 4) * Mat4.scaling(2.5f, 1, 2.5f);
    }
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 100.0f);
    cam.lookAt(Vec3(0, 30, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();
    immutable Mat4[1] palette = [Mat4.identity()];
    if (bench) {
        // 400 spheres of 3.2k triangles each, all on screen.
        auto balls = [lodSphereColored(app, false), lodSphereColored(app, true)];
        scope(exit) foreach (b; balls) { b.destroy(); }
        foreach (c, b; balls)
            timeZones(app, c == 0 ? "400 spheres, plain" : "400 spheres, vertex color", ["gpu.scene", "gpu.frame", "renderer.submit"],
                      (ref FrameContext f) {
                scene.begin(cam);
                foreach (n; 0 .. 400)
                    scene.draw(*b, mat, Vec3(-19 + (n % 20) * 2, 0, -14 + (n / 20) * 1.4f), Vec3(1, 1, 1));
                scene.end(f);
            });
        return true;
    }
    bool ok = true;
    foreach (gpu; [false, true]) {
        import engine.gpu.static_cull : StaticGpuData;
        if (gpu && !StaticGpuData.supported(app.gpu)) continue;
        StaticBuildOptions o;
        o.gpuCull = gpu;
        auto sib = StaticInstanceBuffer.build(app.gpu, meshes, mats, descs, o);
        scope(exit) sib.destroy();
        auto s = capture(app, gpu ? "vcolor_gpu" : "vcolor_cpu", (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = true;
            lights.dir.direction = Vec3(0, 1, 0);
            lights.dir.intensity = 1.0f;
            lights.dir.color = Vec3(1, 1, 1);
            scene.setIblIntensity(0);
            scene.begin(cam);
            Mat4 at(float x, float z) { return Mat4.translation(x, 0, z) * Mat4.scaling(2.5f, 1, 2.5f); }
            scene.drawMatrix(plain, mat, at(-10.5f, -4), Color4.white);
            scene.drawMatrix(colored, mat, at(-7.5f, -4), Color4.white);
            scene.drawMatrix(tangent, mat, at(-4.5f, -4), Color4.white);
            scene.drawMatrix(colored, surf, at(-1.5f, -4), Color4.white);
            scene.drawMatrix(plain, surf, at(1.5f, -4), Color4.white);
            scene.drawSkinned(skinned, mat, at(4.5f, -4), Color4.white, palette[]);
            scene.drawSkinned(plainSkinned, mat, at(7.5f, -4), Color4.white, palette[]);
            scene.drawMatrix(colored, masked, at(10.5f, -4), Color4.white);
            scene.drawMatrix(colored, blended, at(0, 0), Color4.white);
            scene.submitStatic(sib);
            scene.renderShadows(f, lights);
            scene.end(f);
        });
        if (!s.valid) return expect(false, "frame captured");
        import std.math : tan;
        immutable k = (s.h * 0.5f) / (tan(0.45f) * 30);
        ubyte[3] px(float x, float z) {
            immutable ix = cast(uint)(s.w * 0.5f + x * k), iy = cast(uint)(s.h * 0.5f + z * k);
            return [s.at(ix, iy, 0), s.at(ix, iy, 1), s.at(ix, iy, 2)];
        }
        // `kind`: 0 = white, 1 = red to blue.
        void probe(string name, float x, float z, bool isColored) {
            immutable l = px(x - 1, z - 0.3f), r = px(x + 1, z - 0.3f);
            immutable good = isColored
                ? l[0] > 60 && l[0] > l[2] * 1.5f && r[2] > 60 && r[2] > r[0] * 1.5f && l[1] < 12 && r[1] < 12
                : l[0] > 60 && abs(l[0] - l[1]) < 3 && abs(l[0] - l[2]) < 3 && abs(l[0] - r[0]) < 4;
            if (!good) writefln("    %s: left %s right %s", name, l, r);
            ok &= expect(good, name ~ (isColored ? " is colored" : " stays white"));
        }
        immutable tag = gpu ? "gpu " : "cpu ";
        probe(tag ~ "plain", -10.5f, -4, false);
        probe(tag ~ "colored", -7.5f, -4, true);
        probe(tag ~ "tangent", -4.5f, -4, true);
        probe(tag ~ "surface", -1.5f, -4, true);
        probe(tag ~ "surface without colors", 1.5f, -4, false);
        probe(tag ~ "skinned", 4.5f, -4, true);
        probe(tag ~ "skinned without colors", 7.5f, -4, false);
        foreach (i; 0 .. 8) {
            immutable c = i % 4 == 1 || i % 4 == 2;
            probe(tag ~ "static " ~ cast(char)('0' + i), -10.5f + i * 3, 4, c);
        }
        // Alpha: the mask cuts at 0.5, blending fades.
        immutable keep = px(10.5f, -4.8f), cut = px(10.5f, -3.2f);
        ok &= expect(keep[0] + keep[2] > 60 && cut[0] + cut[2] < 10, tag ~ "vertex alpha drives the mask");
        immutable a = px(-0.9f, -0.9f), b = px(-0.9f, 0), c = px(-0.9f, 0.9f);
        ok &= expect(a[0] > b[0] && b[0] > c[0], tag ~ "vertex alpha blends");
    }
    return ok;
}

/// 64x32 sphere on the heap (bench only).
TexMesh* lodSphereColored(ref App app, bool colored) @trusted {
    import core.lifetime : move;
    auto m = new TexMesh;
    auto src = TexMesh.sphere(app.gpu, 64, 25);
    move(src, *m);
    if (colored) {
        auto c = new ubyte[4][65 * 26];
        foreach (ref x; c) x = [255, 128, 64, 255];
        m.setVertexColors(app.gpu, c);
    }
    return m;
}

/// Volumetric light: analytic brightness, sun and local shadows in the air, no
