/// Alpha mask and BC7/BC5 block-compressed texture render checks.
module demo.render_checks.textures;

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

/// `displaceEx` paths, and the opaque control must cast a full shadow.
bool checkMask(ref App app) {
    auto scene = Scene3DTextured.create(app.gpu, 32, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();

    // Left half of every tile is transparent.
    auto px = new ubyte[64 * 64 * 4];
    foreach (y; 0 .. 64) foreach (x; 0 .. 64) {
        px[(y * 64 + x) * 4 .. (y * 64 + x) * 4 + 4] = 255;
        if (x < 32) px[(y * 64 + x) * 4 + 3] = 40;
    }
    auto stripes = Texture.fromPixels(app.gpu, px, 64, 64);
    scope(exit) stripes.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    MaterialParams gp;
    gp.baseColor = [0.6f, 0.6f, 0.6f];
    auto layout = scene.materialLayout();
    auto ground = Material.create(app.gpu, layout, sampler, white, gp, null, null, null, null);
    scope(exit) ground.destroy();
    enum kDisplaceEx = `
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
fn displaceEx(d: DisplaceIn) -> vec3<f32> { return d.localPos + vec3<f32>(0.0, 0.001, 0.0); }
`;
    immutable shader = scene.createSurfaceShader(kDisplaceEx);
    if (shader == 0) return expect(false, "surface shader compiles");
    Material make(uint sh, bool mask) {
        MaterialParams mp;
        mp.baseColor = [0.0f, 0.5f, 0.0f];
        mp.emissionLuminance = 0;
        auto m = Material.create(app.gpu, layout, sampler, stripes, mp, null, null, null, null);
        m.surfaceShader = sh;
        m.renderState = RenderState(BlendMode.opaque, true, true, mask);
        return m;
    }
    auto maskMat = make(0, true);
    scope(exit) maskMat.destroy();
    auto exMat = make(shader, true);
    scope(exit) exMat.destroy();
    auto solidMat = make(0, false);
    scope(exit) solidMat.destroy();

    // Same quad, bound to one joint.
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

    auto meshes = new TexMesh*[1];
    auto mats = new Material*[1];
    () @trusted { meshes[0] = &quad; mats[0] = &maskMat; }();
    auto descs = new StaticInstanceDesc[1];
    enum float H = 3;
    descs[0].model = Mat4.translation(4, H, -4) * Mat4.scaling(4, 1, 4);
    auto sib = StaticInstanceBuffer.build(app.gpu, meshes, mats, descs);
    scope(exit) sib.destroy();

    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 100.0f);
    cam.lookAt(Vec3(0, 30, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    LightList lights;
    scope(exit) lights.release();

    Vec3 localAt;
    bool localPoint;
    Shot shoot(string name, bool local, bool sun) {
        return capture(app, name, (ref FrameContext f) {
            lights.clear();
            lights.dirEnabled = sun;
            lights.dir.direction = Vec3(1, 1, 0).normalized();
            lights.dir.intensity = 3.0f;
            lights.dir.castShadows = true;
            lights.dir.cascades.maxDistance = 80;
            if (local && localPoint) {
                GpuPointLight p;
                p.position = localAt;
                p.range = 20;
                p.intensity = 200;
                p.castShadows = true;
                lights.addPoint(p);
            } else if (local) {
                GpuSpotLight sl;
                sl.position = localAt;
                sl.range = 20;
                sl.intensity = 200;
                sl.castShadows = true;
                sl.innerConeDeg = 45;
                sl.outerConeDeg = 50;
                lights.addSpot(sl);
            }
            scene.begin(cam);
            scene.draw(quad, ground, Vec3(0, 0, 0), Vec3(60, 1, 60));
            scene.drawMatrix(quad, maskMat, Mat4.translation(-4, H, -4) * Mat4.scaling(4, 1, 4), Color4.white);
            scene.drawMatrix(quad, exMat, Mat4.translation(-4, H, 4) * Mat4.scaling(4, 1, 4), Color4.white);
            scene.drawMatrix(quad, solidMat, Mat4.translation(4, H, 4) * Mat4.scaling(4, 1, 4), Color4.white);
            scene.drawSkinned(skinned, maskMat, Mat4.translation(-4, H, 10) * Mat4.scaling(4, 1, 4), Color4.white, palette[]);
            scene.submitStatic(sib);
            scene.renderShadows(f, lights);
            scene.end(f);
        });
    }
    auto s = shoot("mask", false, true);
    if (!s.valid) return expect(false, "frame captured");
    import std.math : tan;
    float lumaAt(ref Shot sh, float wx, float wy, float wz) {
        immutable k = (sh.h * 0.5f) / (tan(0.45f) * (30 - wy));
        return sh.luma(cast(uint)(sh.w * 0.5f + wx * k), cast(uint)(sh.h * 0.5f + wz * k));
    }
    float greenAt(ref Shot sh, float wx, float wy, float wz) {
        immutable k = (sh.h * 0.5f) / (tan(0.45f) * (30 - wy));
        immutable x = cast(uint)(sh.w * 0.5f + wx * k), y = cast(uint)(sh.h * 0.5f + wz * k);
        return sh.at(x, y, 1) - sh.at(x, y, 0);
    }
    immutable lit = lumaAt(s, 0, 0, 0);
    bool ok = expect(lit > 60, "ground is lit");
    void probe(string name, float cx, float cz, bool masked) {
        // Color: left half shows the ground (grey), right half the green quad.
        immutable left = greenAt(s, cx - 1, H, cz), right = greenAt(s, cx + 1, H, cz);
        ok &= expect(right > 20, name ~ ": kept half is drawn");
        ok &= expect(masked ? left < 8 : left > 20, name ~ (masked ? ": masked half is cut" : ": control is not cut"));
        // Shadow lands H units toward -X; the quad's right half covers x in (0, 2).
        immutable shadowKept = lumaAt(s, cx + 1 - H, 0, cz + 1.0f);
        immutable shadowCut = lumaAt(s, cx - 1 - H, 0, cz + 1.0f);
        writefln("  %s: shadow kept %.0f cut %.0f lit %.0f", name, shadowKept, shadowCut, lit);
        ok &= expect(masked ? shadowCut > lit * 0.9f : shadowCut < lit * 0.75f,
                     name ~ (masked ? ": light passes the hole" : ": control casts a full shadow"));
    }
    probe("dynamic", -4, -4, true);
    probe("displaceEx", -4, 4, true);
    probe("skinned", -4, 10, true);
    probe("static", 4, -4, true);
    probe("control", 4, 4, false);

    // Local lights one at a time, 8 units up over each quad: a shadow edge is
    // 1.6x the quad. With no other light, the shadowed ground must match the
    // unlit frame (ambient only) and the ground behind the hole must be lit.
    auto ambient = shoot("mask_ambient", false, false);
    if (!ambient.valid) return expect(false, "frame captured");
    struct Caster { string name; float x, z; bool masked; }
    static immutable Caster[5] casters = [
        Caster("dynamic", -4, -4, true), Caster("displaceEx", -4, 4, true), Caster("skinned", -4, 10, true),
        Caster("static", 4, -4, true), Caster("control", 4, 4, false)];
    foreach (point; [false, true]) foreach (ref c; casters) {
        immutable label = (point ? "point " : "spot ") ~ c.name;
        localAt = Vec3(c.x, 8, c.z);
        localPoint = point;
        auto sh = shoot("mask_local", true, false);
        if (!sh.valid) return expect(false, "frame captured");
        immutable kept = lumaAt(sh, c.x + 2.9f, 0, c.z), keptDark = lumaAt(ambient, c.x + 2.9f, 0, c.z);
        immutable cut = lumaAt(sh, c.x - 2.9f, 0, c.z), cutDark = lumaAt(ambient, c.x - 2.9f, 0, c.z);
        writefln("  %s: kept %.0f (unlit %.0f) cut %.0f (unlit %.0f)", label, kept, keptDark, cut, cutDark);
        ok &= expect(kept - keptDark < 8, label ~ ": kept half casts a full shadow");
        ok &= expect(c.masked ? cut - cutDark > 60 : cut - cutDark < 8,
                     label ~ (c.masked ? ": light passes the hole" : ": control casts a full shadow"));
    }
    immutable coverageOk = checkMaskCoverage(app);
    return ok && coverageOk;
}

/// Distant masked noise: `alphaCoverage` mips keep the fraction of drawn pixels
/// of level 0, plain box mips lose it.
bool checkMaskCoverage(ref App app) {
    import std.random : Random, uniform;
    auto scene = Scene3DTextured.create(app.gpu, 32, false);
    scope(exit) scene.destroy();
    auto quad = TexMesh.quad(app.gpu);
    scope(exit) quad.destroy();
    auto sampler = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) sampler.destroy();
    app.renderer.postSettings() = neutralPost();
    enum N = 512, SIZE = 12.0f;
    auto px = new ubyte[N * N * 4];
    Camera cam = Camera.create(0.9f, WIN_W, WIN_H, 0.5f, 400.0f);
    cam.lookAt(Vec3(0, 60, 0), Vec3(0, 0, 0));
    cam.up = Vec3(0, 0, -1);
    float drawn(string name, float coverage) @safe {
        auto d = TextureDesc.mipped();
        d.alphaCoverage = coverage;
        auto tex = Texture.fromPixels(app.gpu, px, N, N, d);
        scope(exit) tex.destroy();
        MaterialParams mp;
        mp.baseColor = [0, 0, 0];
        mp.emissionColor = [1, 1, 1];
        mp.emissionLuminance = 1;
        auto mat = Material.create(app.gpu, scene.materialLayout(), sampler, tex, mp, null, null, null, null);
        scope(exit) mat.destroy();
        mat.renderState = RenderState(BlendMode.opaque, true, true, true);
        auto sh = capture(app, name, (ref FrameContext f) {
            scene.begin(cam);
            scene.drawMatrix(quad, mat, Mat4.scaling(SIZE, 1, SIZE), Color4.white);
            scene.end(f);
        });
        if (!sh.valid) return -1;
        import std.math : tan;
        immutable k = (sh.h * 0.5f) / (tan(0.45f) * 60);
        immutable r = cast(int)(SIZE * 0.5f * k) - 2;
        uint hit = 0, total = 0;
        foreach (y; -r .. r) foreach (x; -r .. r) {
            total++;
            if (sh.luma(cast(uint)(cast(int) sh.w / 2 + x), cast(uint)(cast(int) sh.h / 2 + y)) > 128) hit++;
        }
        return cast(float) hit / total;
    }
    bool ok = true;
    void check(string name) {
        immutable want = alphaCoverageOf(px, N, N, 0.5f);
        immutable plain = drawn("mask_" ~ name ~ "_plain", 0), kept = drawn("mask_" ~ name ~ "_coverage", 0.5f);
        writefln("  %s coverage: near %.3f, far plain %.3f, far preserved %.3f", name, want, plain, kept);
        ok &= expect(plain < want * 0.8f, name ~ ": plain mips miss the same 20% band (control)");
        ok &= expect(kept > want * 0.8f && kept < want * 1.2f, name ~ ": coverage mips keep it within 20%");
    }
    auto rng = Random(11);
    foreach (i; 0 .. N * N) {
        px[i * 4 .. i * 4 + 4] = 255;
        px[i * 4 + 3] = uniform(0, 100, rng) < 30 ? 255 : 0;
    }
    check("noise");
    // Wire grid, 3 texels every 32: a chain-link fence seen from afar.
    foreach (y; 0 .. N) foreach (x; 0 .. N)
        px[(y * N + x) * 4 + 3] = (x % 32 < 3 || y % 32 < 3) ? 255 : 0;
    check("grid");
    return ok;
}

/// GPU culling of static instances against the CPU path: same frames for a
/// still, turning and jumping camera, over LODs, masks, `displaceEx`, both

/// fallback must look like the blocks.
bool checkBc(ref App app) {
    import core.time : MonoTime;
    import engine.assets.bc : BcQuality, encodeBcLevel;
    import engine.assets.ktx2 : Ktx2Image, TextureCodec, textureLevelBytes, writeKtx2;
    import engine.assets.png : saveRgbaPng;
    import engine.graphics.texture : generateMipChainRgba8, mipCount, mipExtent;
    import std.algorithm.comparison : max;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.math : log10, sin, sqrt;
    import std.path : buildPath;
    import std.random : Random, uniform;
    import bindings.wgpu : WGPUFeatureName;

    if (!app.gpu.hasFeature(WGPUFeatureName.textureCompressionBC)) {
        writeln("  no BC support on this GPU: skipped");
        return true;
    }
    auto rig = QuadRig.create(app);
    scope(exit) rig.destroy();
    auto post = neutralPost();
    post.outputTransfer = OutputTransfer.srgb;
    app.renderer.postSettings() = post;
    bool ok = true;

    /// The texture over black; `opaque_` ignores alpha.
    Shot show(string name, ref Texture tex, bool opaque_) {
        MaterialParams mp;
        mp.flags = MaterialFlags.unlit;
        auto mat = Material.create(app.gpu, rig.scene.materialLayout(), rig.sampler, tex, mp, null, null, null, null);
        scope(exit) mat.destroy();
        if (opaque_) mat.renderState.blend = BlendMode.opaque;
        return capture(app, name, (ref FrameContext f) {
            rig.scene.begin(rig.camera);
            rig.scene.draw(rig.quad, mat, Vec3(0, 0, 0), Vec3(9.4f, 1, 9.4f));
            rig.scene.end(f);
        });
    }
    static int worst(ref Shot a, ref Shot b) {
        int m = 0;
        foreach (i; 0 .. a.px.length) m = max(m, abs(cast(int) a.px[i] - b.px[i]));
        return m;
    }
    static double psnr(ref Shot a, ref Shot b) {
        double e = 0;
        size_t n;
        foreach (i; 0 .. a.px.length) {
            if (i % 4 == 3) continue;
            immutable d = cast(double) a.px[i] - b.px[i];
            e += d * d;
            n++;
        }
        return e == 0 ? 99 : 10 * log10(255.0 * 255.0 * n / e);
    }

    // Random bits, every mode 512 times (every two- and three-subset shape).
    enum N = 256;
    auto rng = Random(5);
    foreach (codec; [TextureCodec.bc7, TextureCodec.bc5]) {
        auto blocks = new ubyte[textureLevelBytes(codec, N, N, 0)];
        foreach (i, ref b; blocks) b = cast(ubyte) uniform(0, 256, rng);
        if (codec == TextureCodec.bc7)
            foreach (i; 0 .. blocks.length / 16) {
                immutable m = i % 8;
                blocks[i * 16] = cast(ubyte)((blocks[i * 16] & ~((2 << m) - 1)) | (1 << m));
            }
        Ktx2Image img;
        img.codec = codec;
        img.width = img.height = N;
        img.levels = [blocks];
        auto gpuTex = Texture.fromKtx2(app.gpu, img, false);
        scope(exit) gpuTex.destroy();
        auto cpuTex = Texture.fromKtx2(app.gpu, img, false, true);
        scope(exit) cpuTex.destroy();
        ok &= expect(gpuTex.normalXy == (codec == TextureCodec.bc5) && !cpuTex.normalXy, "only BC5 on the GPU lacks Z");
        if (codec == TextureCodec.bc5) {
            // Blue differs by design (Z is rebuilt on the CPU): compare red and green.
            auto a = show("bc5_gpu", gpuTex, true), b = show("bc5_cpu", cpuTex, true);
            // The CPU follows the specification (sevenths, 8 bits). An RX 6600 uses
            // weights in 64ths and more bits (checked: with those weights the worst
            // difference is one output step): up to 1.7 + 0.5 codes for random
            // endpoints. Compare in linear: the output curve magnifies that near black.
            static float linear(ubyte v) {
                immutable float c = v / 255.0f;
                return 255 * (c <= 0.04045f ? c / 12.92f : ((c + 0.055f) / 1.055f) ^^ 2.4f);
            }
            float m = 0;
            foreach (i; 0 .. a.px.length) if (i % 4 < 2) m = max(m, abs(linear(a.px[i]) - linear(b.px[i])));
            writefln("  bc5 random blocks: worst difference GPU - CPU %.2f codes", m);
            // Plus the rounding of the captures (up to 1.2 codes each near white).
            ok &= expect(a.valid && m <= 4.0f, "BC5 decoder matches the GPU");
            continue;
        }
        foreach (opaque_; [true, false]) {
            auto a = show(opaque_ ? "bc7_gpu" : "bc7_gpu_alpha", gpuTex, opaque_);
            auto b = show(opaque_ ? "bc7_cpu" : "bc7_cpu_alpha", cpuTex, opaque_);
            immutable m = worst(a, b);
            writefln("  bc7 random blocks%s: worst difference GPU - CPU %s", opaque_ ? "" : " (alpha)", m);
            ok &= expect(a.valid && m == 0, "BC7 decoder matches the GPU");
        }
    }

    // A picture: source against its compressed files, through every loading path.
    auto dir = buildPath(tempDir(), "dawnforge-bc-check");
    mkdirRecurse(dir);
    scope(exit) if (dir.exists) rmdirRecurse(dir);
    immutable uint P = bench ? 2048 : 512;
    auto px = new ubyte[cast(size_t) P * P * 4];
    auto bump = new ubyte[cast(size_t) P * P * 4];
    foreach (y; 0 .. P) foreach (x; 0 .. P) {
        immutable float fx = x * 512.0f / P, fy = y * 512.0f / P;
        auto o = px[(cast(size_t) y * P + x) * 4 .. (cast(size_t) y * P + x) * 4 + 4];
        immutable brick = (cast(int)(fx / 64 + (cast(int)(fy / 32) & 1) * 0.5f) * 37 + cast(int)(fy / 32) * 91) & 31;
        immutable mortar = (cast(int) fy % 32 < 3) || (cast(int)(fx + (cast(int)(fy / 32) & 1) * 32) % 64 < 3);
        immutable int grain = uniform(-6, 7, rng);
        o[0] = cast(ubyte)((mortar ? 170 : 130 + brick) + grain);
        o[1] = cast(ubyte)((mortar ? 165 : 62 + brick) + grain);
        o[2] = cast(ubyte)((mortar ? 160 : 48 + brick / 2) + grain);
        o[3] = 255;
        immutable float dx = 0.5f * sin(fx * 0.2f) * (1 + 0.3f * sin(fy * 0.05f)), dy = 0.4f * sin(fy * 0.17f + fx * 0.03f);
        immutable l = sqrt(dx * dx + dy * dy + 1);
        auto b = bump[(cast(size_t) y * P + x) * 4 .. (cast(size_t) y * P + x) * 4 + 4];
        b[0] = cast(ubyte)((-dx / l * 0.5f + 0.5f) * 255 + 0.5f);
        b[1] = cast(ubyte)((-dy / l * 0.5f + 0.5f) * 255 + 0.5f);
        b[2] = cast(ubyte)((1 / l * 0.5f + 0.5f) * 255 + 0.5f);
        b[3] = 255;
    }
    Ktx2Image pack(const(ubyte)[] src, TextureCodec codec, bool srgb) {
        Ktx2Image img;
        img.codec = codec;
        img.srgb = srgb;
        img.width = img.height = P;
        immutable n = mipCount(P, P);
        size_t bytes = 0;
        foreach (l; 1 .. n) bytes += textureLevelBytes(TextureCodec.rgba8, P, P, l);
        auto tail = new ubyte[bytes];
        generateMipChainRgba8(src, P, P, tail, n, codec == TextureCodec.bc5, srgb);
        size_t off = 0;
        foreach (l; 0 .. n) {
            immutable b = textureLevelBytes(TextureCodec.rgba8, P, P, l);
            auto lv = l == 0 ? src : tail[off .. off + b];
            if (l > 0) off += b;
            img.levels ~= encodeBcLevel(lv, mipExtent(P, l), mipExtent(P, l), codec == TextureCodec.bc7);
        }
        return img;
    }
    auto color = pack(px, TextureCodec.bc7, true);
    auto png = buildPath(dir, "wall.png"), plainKtx = buildPath(dir, "plain.ktx2"), zstdKtx = buildPath(dir, "wall.ktx2");
    saveRgbaPng(png, px, P, P);
    () @trusted {
        write(plainKtx, writeKtx2(color));
        write(zstdKtx, writeKtx2(color, 3));
    }();
    auto desc = TextureDesc.mippedSrgb();
    auto reference = Texture.fromImageFile(app.gpu, png, desc);
    scope(exit) reference.destroy();
    auto sideDesc = desc;
    sideDesc.compressed = true;
    auto sidecar = Texture.fromImageFile(app.gpu, png, sideDesc);
    scope(exit) sidecar.destroy();
    auto direct = Texture.fromImageFile(app.gpu, plainKtx, desc);
    scope(exit) direct.destroy();
    auto decoded = Texture.fromKtx2(app.gpu, color, true, true);
    scope(exit) decoded.destroy();
    ok &= expect(sidecar.format == WGPUTextureFormat.bc7RgbaUnormSrgb && direct.format == sidecar.format
        && sidecar.mipLevels == reference.mipLevels, "KTX2 beside the image is used");
    ok &= expect(reference.format == WGPUTextureFormat.rgba8UnormSrgb, "off by default");
    ok &= expect(sidecar.gpuBytes * 4 <= reference.gpuBytes + 64 * 4, "a quarter of the memory");
    if (!bench) {
        auto a = show("bc_source", reference, true), b = show("bc_sidecar", sidecar, true),
            c = show("bc_direct", direct, true), d = show("bc_decoded", decoded, true);
        writefln("  picture: PSNR %.1f dB, zstd against plain worst %s, fallback against blocks worst %s",
            psnr(a, b), worst(b, c), worst(b, d));
        ok &= expect(a.valid && psnr(a, b) > 36, "compressed picture looks like its source");
        ok &= expect(worst(b, c) == 0, "zstd is lossless");
        ok &= expect(worst(b, d) <= 1, "fallback looks like the blocks");
    }

    // Normal map: BC5 with rebuilt Z against RGBA8, lit from the side.
    auto normals = pack(bump, TextureCodec.bc5, false);
    auto rgbaNormal = Texture.fromPixels(app.gpu, bump, P, P, TextureDesc.mippedNormal());
    scope(exit) rgbaNormal.destroy();
    auto bc5 = Texture.fromKtx2(app.gpu, normals, false);
    scope(exit) bc5.destroy();
    auto bc5cpu = Texture.fromKtx2(app.gpu, normals, false, true);
    scope(exit) bc5cpu.destroy();
    auto white = Texture.solid(app.gpu, 255, 255, 255);
    scope(exit) white.destroy();
    auto smp = Sampler.create(app.gpu, TextureFilter.linear, TextureWrap.repeat);
    scope(exit) smp.destroy();
    LightList lights;
    scope(exit) lights.release();
    if (!bench) {
        Shot lit(string name, ref Texture n) {
            MaterialParams mp;
            mp.flags = MaterialFlags.normal;
            auto mat = Material.create(app.gpu, rig.scene.materialLayout(), smp, white, mp, null, () @trusted { return &n; }(), null, null);
            scope(exit) mat.destroy();
            return capture(app, name, (ref FrameContext f) {
                lights.clear();
                lights.dirEnabled = true;
                lights.dir.direction = Vec3(1, 1, 0.4f).normalized();
                lights.dir.intensity = 1;
                lights.dir.castShadows = false;
                rig.scene.setIblIntensity(0);
                rig.scene.begin(rig.camera);
                rig.scene.draw(rig.quad, mat, Vec3(0, 0, 0), Vec3(9.4f, 1, 9.4f));
                rig.scene.renderShadows(f, lights);
                rig.scene.end(f);
            });
        }
        auto a = lit("bc_normal_rgba", rgbaNormal), b = lit("bc_normal_bc5", bc5), c = lit("bc_normal_fallback", bc5cpu);
        auto flat = lit("bc_normal_flat", white);
        writefln("  normal map: BC5 against RGBA8 PSNR %.1f dB (a white map: %.1f), fallback against BC5 %.1f dB",
            psnr(a, b), psnr(a, flat), psnr(b, c));
        ok &= expect(a.valid && psnr(a, b) > 38, "BC5 normals shade like RGBA8 normals");
        ok &= expect(psnr(b, c) > 38, "the fallback shades like BC5");
    }

    if (bench) {
        double ms(scope Texture delegate() @safe load) {
            double best = 1e9;
            foreach (_; 0 .. 5) {
                immutable t = MonoTime.currTime;
                auto tex = load();
                immutable e = (MonoTime.currTime - t).total!"usecs" / 1000.0;
                tex.destroy();
                if (e < best) best = e;
            }
            return best;
        }
        import std.file : getSize;
        immutable tp = ms(() => Texture.fromImageFile(app.gpu, png, desc));
        immutable tk = ms(() => Texture.fromImageFile(app.gpu, plainKtx, desc));
        immutable tz = ms(() => Texture.fromImageFile(app.gpu, zstdKtx, desc));
        immutable td = ms(() => Texture.fromKtx2(app.gpu, color, true, true));
        writefln("  bench %sx%s color map with mips, best of 5", P, P);
        writefln("    PNG          %7.1f ms  %6.2f MiB file  %6.2f MiB GPU", tp, getSize(png) / 1048576.0, reference.gpuBytes / 1048576.0);
        writefln("    KTX2 BC7     %7.1f ms  %6.2f MiB file  %6.2f MiB GPU", tk, getSize(plainKtx) / 1048576.0, direct.gpuBytes / 1048576.0);
        writefln("    KTX2 + zstd  %7.1f ms  %6.2f MiB file  %6.2f MiB GPU", tz, getSize(zstdKtx) / 1048576.0, sidecar.gpuBytes / 1048576.0);
        writefln("    BC7 decoded to RGBA8 on the CPU %.1f ms", td);
    }
    return ok;
}

/// E13: wires thinner than a pixel. Plain wires break up, thin ones keep their
