/// Shared harness, capture rig, and pixel helpers for `render-check`.
module demo.render_checks.harness;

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

@safe:

uint WIN_W = 640;
uint WIN_H = 480;
bool bench;

/// One captured frame (tightly packed RGBA8).
struct Shot {
    const(ubyte)[] px;
    uint w, h;

    bool valid() const { return px.length == cast(size_t) w * h * 4 && px.length > 0; }
    ubyte at(uint x, uint y, uint ch) const { return px[(cast(size_t) y * w + x) * 4 + ch]; }
    float luma(uint x, uint y) const {
        return 0.299f * at(x, y, 0) + 0.587f * at(x, y, 1) + 0.114f * at(x, y, 2);
    }
}

string dumpDir;

/// Render `warmup + 1` frames with `draw` and capture the last one.
Shot capture(ref App app, string name, scope void delegate(ref FrameContext) @safe draw,
                     uint warmup = 2, Color4 clear = Color4(0, 0, 0, 1)) {
    foreach (rep; 0 .. warmup + 1) {
        app.pollEvents();
        auto frame = app.beginFrame(clear);
        if (!frame.valid) return Shot.init;
        draw(frame);
        app.resolvePost(frame);
        if (rep == warmup) app.requestCapture();
        app.endFrame(frame);
    }
    Shot s;
    s.px = app.readCapture(s.w, s.h);
    if (dumpDir.length && s.valid) {
        import engine.assets.png : saveRgbaPng;
        saveRgbaPng(dumpDir ~ "/" ~ name ~ ".png", s.px, s.w, s.h);
    }
    return s;
}

/// Print the profiler zones whose name starts with one of `prefixes`, averaged
/// over 240 frames. Only with `--bench`.
void timeZones(ref App app, string label, scope const(string)[] prefixes,
                       scope void delegate(ref FrameContext) @safe draw) {
    import engine.devtools.profiler : enableProfiler, profilerReport, resetProfilerStats;
    import std.algorithm.searching : startsWith;
    if (!bench) return;
    void frames(uint n) {
        foreach (_; 0 .. n) {
            app.pollEvents();
            auto frame = app.beginFrame(Color4(0, 0, 0, 1));
            if (!frame.valid) return;
            draw(frame);
            app.resolvePost(frame);
            app.endFrame(frame);
        }
    }
    enableProfiler(true);
    frames(30);
    resetProfilerStats();
    frames(240);
    writefln("  bench %s (%sx%s)", label, app.window.width(), app.window.height());
    foreach (ref r; profilerReport()) {
        if (r.meanMs <= 0) continue;
        foreach (p; prefixes)
            if (r.name.startsWith(p)) { writefln("    %-36s mean %.3f ms  p95 %.3f", r.name, r.meanMs, r.p95); break; }
    }
    enableProfiler(false);
}

bool expect(bool ok, string what) {
    if (bench) return true; // pixel checks assume the default window size
    writeln("  ", ok ? "ok   " : "FAIL ", what);
    return ok;
}

/// Full-screen unlit quad facing the camera.
struct QuadRig {
    Scene3DTextured scene;
    TexMesh quad;
    Sampler sampler;
    Camera camera;

    @disable this(this);

    static QuadRig create(ref App app) {
        QuadRig r;
        r.scene = Scene3DTextured.create(app.gpu, 16, false);
        r.quad = TexMesh.quad(app.gpu);
        r.sampler = Sampler.create(app.gpu, TextureFilter.nearest, TextureWrap.clamp);
        r.camera = Camera.create(0.9f, WIN_W, WIN_H, 0.1f, 100.0f);
        r.camera.lookAt(Vec3(0, 10, 0), Vec3(0, 0, 0));
        r.camera.up = Vec3(0, 0, -1);
        return r;
    }

    void destroy() {
        scene.destroy();
        quad.destroy();
        sampler.destroy();
    }
}

PostSettings neutralPost() {
    PostSettings p;
    p.bloom = false;
    p.fxaa = false;
    p.tonemapMode = 2;
    return p;
}

TexMesh lodSphere(ref App app, uint segments, uint rings) {
    import engine.graphics.types : TexVert;
    import std.math : cos, PI, sin;
    TexVert[] verts;
    ushort[] idx;
    uint[2] first, count;
    foreach (l; 0 .. 2) {
        immutable seg = segments >> l, ring = rings >> l;
        immutable base = cast(uint) verts.length;
        first[l] = cast(uint) idx.length;
        foreach (y; 0 .. ring + 1) foreach (x; 0 .. seg + 1) {
            immutable float phi = cast(float) PI * y / ring, th = 2 * cast(float) PI * x / seg;
            immutable float nx = sin(phi) * cos(th), ny = cos(phi), nz = sin(phi) * sin(th);
            verts ~= TexVert([nx * 0.5f, ny * 0.5f, nz * 0.5f], [nx, ny, nz],
                             [cast(float) x / seg, cast(float) y / ring]);
        }
        foreach (y; 0 .. ring) foreach (x; 0 .. seg) {
            immutable a = cast(ushort)(base + y * (seg + 1) + x), b = cast(ushort)(a + seg + 1);
            idx ~= [a, cast(ushort)(a + 1), b, cast(ushort)(a + 1), cast(ushort)(b + 1), b];
        }
        count[l] = cast(uint) idx.length - first[l];
    }
    auto m = TexMesh.fromData(app.gpu, verts, idx);
    immutable float[2] errors = [0.0f, 0.02f];
    m.setLodChain(first[], count[], errors[], 1);
    return m;
}

/// One triangle: three 16-bit indices, not a multiple of 4 bytes.
TexMesh oddTriangle(ref App app) {
    import engine.graphics.types : TexVert;
    auto verts = [TexVert([-0.5f, 0, 0], [0, 0, 1], [0, 1]), TexVert([0.5f, 0, 0], [0, 0, 1], [1, 1]),
                  TexVert([0, 1, 0], [0, 0, 1], [0.5f, 0])];
    ushort[] idx = [0, 1, 2];
    return TexMesh.fromData(app.gpu, verts, idx);
}

/// Scene inputs of post passes: depth, camera and normals against known

int windowDiff(ref const Shot a, ref const Shot b, uint px, uint py) {
    int worst = 0;
    foreach (dy; -8 .. 8) foreach (dx; -8 .. 8) foreach (c; 0 .. 3) {
        immutable d = abs(a.at(px + dx, py + dy, c) - b.at(px + dx, py + dy, c));
        if (d > worst) worst = d;
    }
    return worst;
}

/// Mean of red minus green in a 8x8 window.
int rednessAt(ref const Shot s, uint px, uint py) {
    int sum = 0;
    foreach (dy; -4 .. 4) foreach (dx; -4 .. 4) sum += s.at(px + dx, py + dy, 0) - s.at(px + dx, py + dy, 1);
    return sum / 64;
}

uint pixelsDiffering(ref const Shot a, ref const Shot b) {
    uint n = 0;
    foreach (y; 0 .. a.h) foreach (x; 0 .. a.w) foreach (c; 0 .. 3)
        if (a.at(x, y, c) != b.at(x, y, c)) { n++; break; }
    return n;
}

/// Screen position of a point under the top-down camera of the decal checks.
uint[2] decalPixel(float x, float y, float z) {
    import std.math : tan;
    immutable k = (WIN_H * 0.5f) / (tan(0.45f) * (10 - y));
    return [cast(uint)(WIN_W * 0.5f + x * k), cast(uint)(WIN_H * 0.5f + z * k)];
}

/// Decals on every lit surface that writes depth: they equal the same surface
