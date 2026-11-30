/// Projected decals (skid marks, impacts, puddles, paint).
///
/// `DecalSystem` is a fixed-capacity POD ring buffer: `spawn` overwrites the
/// oldest decal when full, `update` ages decals and fades them out at the end
/// of their lifetime. `DecalRenderer` uploads the visible ones; they are culled
/// into the light clusters and applied by the lit shaders **before lighting**
/// (`common/decals.wgsl`), so a decal changes the surface material (color,
/// normal, roughness, metalness) and is lit once, with the rest of it. Every
/// lit surface that writes depth receives decals, terrain included. No
/// allocation after creation.
///
///   auto decals = DecalSystem.create(1024);
///   auto dr = DecalRenderer.create(gpu, scene, albedoLayers, normalLayers, 256);
///   dr.attach(scene);
///   decals.spawn(hit.point, hit.normal, Vec2(2, 2), 1.0f, angle, layer);
///   // per frame, before scene.end:  decals.update(dt); dr.update(decals, camera);
module engine.graphics.decals;

import std.math : cos, sin, sqrt, abs;

import bindings.wgpu;
import engine.core.log;
import engine.core.pod : isPod, Pod;
import engine.gpu.context : GpuContext;
import engine.devtools.profiler : profileZone;
import engine.gpu.clustered : DECAL_RECORD_SIZE;
public import engine.gpu.pipeline : DecalReceiver, DecalTarget;
import engine.graphics.texture : Sampler, SamplerDesc, TextureArray, TextureDesc, TextureFilter, TextureWrap;
import engine.math.frustum : Frustum;
import engine.math.vec : Vec2, Vec3;
import engine.scene.camera : Camera;
import engine.scene.scene3d_textured : Scene3DTextured;

@safe:

/// GPU record of one decal (192 bytes, WGSL `DecalData`).
struct DecalInstanceGpu {
    float[16] model;
    float[16] invModel;
    float[4] tint = [1, 1, 1, 1];
    /// layer, opacity (after fades), angle-fade start (cos), normal strength.
    float[4] params = [0, 1, 0.3f, 1];
    /// roughness, metallic, wetness response, bounding radius (set by `gather`).
    float[4] params2 = [0.8f, 0, 1, 0];
    /// clear coat removal, transmission blocking, normal blend.
    float[3] params3 = [1, 1, 0];
    uint channels = uint.max;
}

static assert(isPod!DecalInstanceGpu && DecalInstanceGpu.sizeof == DECAL_RECORD_SIZE);

/// Decals one camera can show (`clustered_cull_cs.wgsl` `MAX_DECALS`).
enum uint MAX_VISIBLE_DECALS = 2048;

/// Optional spawn parameters.
struct DecalStyle {
    float[4] tint = [1, 1, 1, 1];
    float opacity = 1.0f;
    /// Faces whose normal is more than ~acos(angleFade) away from the
    /// projection axis fade out (prevents stretching on steep faces).
    float angleFade = 0.35f;
    /// Strength of the decal normal map.
    float normalStrength = 1.0f;
    /// Material of the decal where it is opaque. With an ORM array these
    /// multiply its G and B channels.
    float roughness = 0.8f;
    float metallic = 0.0f;
    /// 0 = ignores rain wetness, 1 = darkens / glosses like the ground.
    float wetness = 1.0f;
    /// Seconds before fading starts (0 = permanent until overwritten).
    float lifetime = 0.0f;
    /// Fade-out duration after `lifetime`.
    float fadeOut = 2.0f;
    /// Share of the surface's clear coat the decal removes (paint under a
    /// scratch or mud loses its glossy layer). 0 keeps the coat on top.
    float coatRemoval = 1.0f;
    /// Share of the surface's transmission the decal blocks: 1 makes glass
    /// opaque under it (holes, paint), 0 leaves it see-through (tinted by the
    /// decal color).
    float transmissionBlock = 1.0f;
    /// 0 adds the decal normal over the surface's detail, 1 replaces it (the
    /// surface becomes flat under the decal, plus the decal normal).
    float normalBlend = 0.0f;
    /// The decal paints a surface when these bits and the surface's
    /// `decalChannels` (`MaterialParams`, `TerrainRenderSettings`) share one.
    /// Both default to every channel.
    uint channels = uint.max;
}

struct Decal {
    DecalInstanceGpu gpu;
    Vec3 center;
    float radius = 0;
    float age = 0;
    float lifetime = 0;
    float fadeOut = 0;
    float baseOpacity = 1;
    bool alive = false;
}

static assert(isPod!Decal);

struct DecalSystem {
    Pod!Decal[] ring;
    /// Next slot to write (the oldest decal once the ring is full).
    uint head;
    uint liveCount;
    /// Visible instances for this frame (filled by `gather`).
    Pod!DecalInstanceGpu[] visible;
    uint visibleCount;

    static DecalSystem create(uint capacity) {
        assert(capacity > 0);
        DecalSystem s;
        s.ring = new Decal[capacity];
        s.visible = new DecalInstanceGpu[capacity];
        return s;
    }

    uint capacity() const pure nothrow @nogc { return cast(uint) ring.length; }

    /// Spawn a decal on a surface point. `normal` points out of the surface
    /// (projection axis), `size` is the footprint, `depth` the projection
    /// thickness, `rotation` spins it around the normal (radians). Returns
    /// the slot index. Overwrites the oldest decal when full.
    uint spawn(Vec3 position, Vec3 normal, Vec2 size, float depth, float rotation, uint layer,
               DecalStyle style = DecalStyle.init) pure nothrow @nogc {
        immutable slot = head;
        head = (head + 1) % capacity();
        auto d = &ring[slot];
        if (!d.alive) liveCount++;
        *d = Decal.init;
        d.alive = true;
        d.lifetime = style.lifetime;
        d.fadeOut = style.fadeOut > 0 ? style.fadeOut : 0.001f;
        d.baseOpacity = style.opacity;
        buildMatrices(position, normal, size, depth, rotation, d.gpu.model, d.gpu.invModel);
        d.gpu.tint = style.tint;
        d.gpu.params = [cast(float) layer, style.opacity, style.angleFade, style.normalStrength];
        d.gpu.params2 = [style.roughness, style.metallic, style.wetness, 0];
        d.gpu.params3 = [style.coatRemoval, style.transmissionBlock, style.normalBlend];
        d.gpu.channels = style.channels;
        d.center = position;
        d.radius = 0.5f * sqrt(size.x * size.x + size.y * size.y + depth * depth);
        return slot;
    }

    /// Remove a decal.
    void kill(uint slot) pure nothrow @nogc {
        if (slot < ring.length && ring[slot].alive) {
            ring[slot].alive = false;
            liveCount--;
        }
    }

    void clear() pure nothrow @nogc {
        foreach (ref d; ring) d.alive = false;
        liveCount = 0;
        head = 0;
    }

    /// Age decals; expired ones are removed, fading ones lose opacity.
    void update(float dt) pure nothrow @nogc {
        foreach (ref d; ring) {
            if (!d.alive) continue;
            d.age += dt;
            if (d.lifetime <= 0) continue;
            immutable t = (d.age - d.lifetime) / d.fadeOut;
            if (t >= 1.0f) {
                d.alive = false;
                liveCount--;
            } else if (t > 0) {
                d.gpu.params[1] = d.baseOpacity * (1.0f - t);
            }
        }
    }

    /// Fill `visible` with the decals intersecting `view`, oldest first (a later
    /// record covers an earlier one). Returns the count.
    uint gather(ref const Frustum view) pure nothrow @nogc {
        uint n = 0;
        // From `head`: the oldest slot first, so a higher index is a newer decal.
        foreach (i; 0 .. ring.length) {
            auto d = &ring[(head + i) % ring.length];
            if (!d.alive || !view.intersectsSphere(d.center, d.radius)) continue;
            visible[n] = d.gpu;
            visible[n++].params2[3] = d.radius; // cluster culling pretest
        }
        visibleCount = n;
        return n;
    }
}

/// Column-major model matrix: X = tangent (rotated around `normal`),
/// Y = bitangent, Z = normal; scaled by (size.x, size.y, depth).
void buildMatrices(Vec3 pos, Vec3 normal, Vec2 size, float depth, float rotation,
                   out float[16] model, out float[16] inv) pure nothrow @nogc {
    immutable Z = normal.normalized();
    immutable ref_ = abs(Z.y) < 0.95f ? Vec3(0, 1, 0) : Vec3(1, 0, 0);
    immutable X0 = ref_.cross(Z).normalized();
    immutable Y0 = Z.cross(X0);
    immutable c = cos(rotation), s = sin(rotation);
    immutable X = X0 * c + Y0 * s;
    immutable Y = Z.cross(X);
    immutable sx = size.x > 1e-4f ? size.x : 1e-4f;
    immutable sy = size.y > 1e-4f ? size.y : 1e-4f;
    immutable sz = depth > 1e-4f ? depth : 1e-4f;
    model = [X.x * sx, X.y * sx, X.z * sx, 0,
             Y.x * sy, Y.y * sy, Y.z * sy, 0,
             Z.x * sz, Z.y * sz, Z.z * sz, 0,
             pos.x, pos.y, pos.z, 1];
    // Inverse of an orthonormal basis with scale: rows = axis / scale.
    immutable Xi = X * (1.0f / sx), Yi = Y * (1.0f / sy), Zi = Z * (1.0f / sz);
    inv = [Xi.x, Yi.x, Zi.x, 0,
           Xi.y, Yi.y, Zi.y, 0,
           Xi.z, Yi.z, Zi.z, 0,
           -Xi.dot(pos), -Yi.dot(pos), -Zi.dot(pos), 1];
}

/// GPU side: decal texture arrays and the record buffer.
struct DecalRenderer {
    private WGPUDevice device;
    private WGPUQueue queue;
    private TextureArray albedo, normal, orm;
    private Sampler sampler;
    private WGPUBuffer recordBuf;
    private uint recordCapacity;
    private uint drawCount;
    private Scene3DTextured* scene;

    @disable this(this);

    /// `albedoLayers` (RGBA, alpha = coverage) and `normalLayers` are
    /// `size²` RGBA8 each. `capacity` must be ≥ the system capacity; one camera
    /// shows at most `MAX_VISIBLE_DECALS` of them (the newest).
    /// `srgbAlbedo` marks the albedo RGB as sRGB color (coverage alpha stays linear).
    /// `ormLayers` (optional, same count and size) give per-texel occlusion,
    /// roughness and metalness; without them the style values apply as they are.
    static DecalRenderer create(ref GpuContext gpu, ref Scene3DTextured scene,
                                scope const(ubyte)[][] albedoLayers, scope const(ubyte)[][] normalLayers,
                                uint size, uint capacity, bool srgbAlbedo = false,
                                scope const(ubyte)[][] ormLayers = null) @trusted {
        DecalRenderer r;
        r.device = gpu.getDevice();
        r.queue = gpu.getQueue();
        TextureDesc cd;
        cd.generateMips = true;
        TextureDesc nd = cd;
        nd.normalMap = true;
        cd.srgb = srgbAlbedo;
        r.albedo = TextureArray.fromLayers(gpu, albedoLayers, size, size, cd);
        r.normal = TextureArray.fromLayers(gpu, normalLayers, size, size, nd);
        TextureDesc od;
        od.generateMips = true;
        if (ormLayers.length) {
            assert(ormLayers.length == albedoLayers.length);
            r.orm = TextureArray.fromLayers(gpu, ormLayers, size, size, od);
        } else {
            // One white slice: layer indices clamp to it.
            static immutable ubyte[4] white = [255, 255, 255, 255];
            const(ubyte)[][1] one = [white[]];
            r.orm = TextureArray.fromLayers(gpu, one[], 1, 1, od);
        }
        r.sampler = Sampler.create(gpu, SamplerDesc(TextureFilter.linear, TextureWrap.clamp, 4));

        r.recordCapacity = capacity;
        WGPUBufferDescriptor bd;
        bd.size = cast(ulong) capacity * DecalInstanceGpu.sizeof;
        bd.usage = WGPUBufferUsage.storage | WGPUBufferUsage.copyDst;
        r.recordBuf = wgpuDeviceCreateBuffer(r.device, &bd);
        info("Decal renderer: ", albedoLayers.length, " layers ", size, "², capacity ", capacity);
        return r;
    }

    /// Bind the decals to `scene`, which must not move afterwards.
    void attach(ref Scene3DTextured scene) @trusted {
        this.scene = &scene;
        scene.setDecalResources(recordBuf, cast(ulong) recordCapacity * DecalInstanceGpu.sizeof,
                                albedo.view, normal.view, orm.view, sampler.sampler);
    }

    /// Decals uploaded by the last `update`.
    uint drawnCount() const nothrow @nogc { return drawCount; }

    /// Cull against the camera and upload the visible records (before `scene.end`).
    void update(ref DecalSystem sys, ref const Camera camera) nothrow @nogc @trusted {
        auto z = profileZone!"decals.update"();
        immutable f = Frustum.fromViewProj(camera.viewProjection());
        uint n = sys.gather(f);
        immutable limit = recordCapacity < MAX_VISIBLE_DECALS ? recordCapacity : MAX_VISIBLE_DECALS;
        immutable first = n > limit ? n - limit : 0; // keep the newest
        n -= first;
        if (n > 0) wgpuQueueWriteBuffer(queue, recordBuf, 0, sys.visible.ptr + first, n * DecalInstanceGpu.sizeof);
        drawCount = n;
        if (scene !is null) scene.setDecalCount(n);
    }

    void detach() nothrow @nogc {
        if (scene !is null) scene.setDecalResources(null, 0, null, null, null, null);
        scene = null;
    }

    void destroy() nothrow @nogc @trusted {
        detach();
        if (recordBuf !is null) { wgpuBufferRelease(recordBuf); recordBuf = null; }
        albedo.destroy();
        normal.destroy();
        orm.destroy();
        sampler.destroy();
    }
}

/// Procedural decal layers for demos and tests (`size²` RGBA8): 0 = tire
/// skid, 1 = impact crack, 2 = mud splat, 3 = painted arrow.
void proceduralDecalLayers(uint size, out ubyte[][4] albedo, out ubyte[][4] normal) {
    import engine.math.noise : valueNoise2D;
    static float valueNoise(float x, float y, uint seed) { return valueNoise2D(x, y, seed); }
    foreach (l; 0 .. 4) {
        albedo[l] = new ubyte[size * size * 4];
        normal[l] = new ubyte[size * size * 4];
        auto hgt = new float[size * size];
        foreach (y; 0 .. size)
            foreach (x; 0 .. size) {
                immutable u = (x + 0.5f) / size * 2 - 1, v = (y + 0.5f) / size * 2 - 1;
                immutable r = sqrt(u * u + v * v);
                immutable n = valueNoise(x * 0.11f, y * 0.11f, 17 + l) * 0.6f + valueNoise(x * 0.37f, y * 0.37f, 31 + l) * 0.4f;
                float a = 0, h = 0;
                float[3] c = [0.05f, 0.05f, 0.05f];
                final switch (l) {
                    case 0: // two tire tracks along V
                        immutable band = abs(abs(u) - 0.5f);
                        a = (1 - smoothstep(0.12f, 0.2f, band)) * (0.55f + 0.45f * n);
                        immutable tread = (cast(int)((v + 1) * 18) & 1) ? 0.85f : 1.0f;
                        a *= tread;
                        c = [0.03f, 0.03f, 0.03f];
                        h = a;
                        break;
                    case 1: // radial cracks + scorch
                        immutable ang = atan2Approx(v, u);
                        immutable crack = abs(sin(ang * 7 + n * 3));
                        a = (1 - smoothstep(0.2f, 0.95f, r)) * (0.5f + 0.5f * (crack < 0.15f ? 1 : 0)) + (1 - smoothstep(0, 0.25f, r)) * 0.5f;
                        c = [0.06f, 0.05f, 0.045f];
                        h = -(crack < 0.15f ? 1 : 0) * (1 - r);
                        break;
                    case 2: // mud splat
                        a = 1 - smoothstep(0.45f + 0.35f * n, 0.6f + 0.35f * n, r);
                        c = [0.16f, 0.11f, 0.06f];
                        h = a * n;
                        break;
                    case 3: // arrow pointing +V
                        immutable shaft = abs(u) < 0.12f && v > -0.7f && v < 0.3f;
                        immutable head = v >= 0.3f && v < 0.85f && abs(u) < (0.85f - v) * 0.9f;
                        a = (shaft || head) ? 0.92f * (0.8f + 0.2f * n) : 0;
                        c = [0.85f, 0.78f, 0.12f];
                        h = a * 0.2f;
                        break;
                }
                immutable i = (y * size + x) * 4;
                foreach (k; 0 .. 3) albedo[l][i + k] = toByte(c[k] * (0.8f + 0.4f * n));
                albedo[l][i + 3] = toByte(a < 0 ? 0 : (a > 1 ? 1 : a));
                hgt[y * size + x] = h;
            }
        foreach (y; 0 .. size)
            foreach (x; 0 .. size) {
                immutable hl = hgt[y * size + (x > 0 ? x - 1 : x)], hr = hgt[y * size + (x + 1 < size ? x + 1 : x)];
                immutable hd = hgt[(y > 0 ? y - 1 : y) * size + x], hu = hgt[(y + 1 < size ? y + 1 : y) * size + x];
                immutable nv = Vec3((hl - hr) * 4, (hd - hu) * 4, 1).normalized();
                immutable i = (y * size + x) * 4;
                normal[l][i] = toByte(nv.x * 0.5f + 0.5f);
                normal[l][i + 1] = toByte(nv.y * 0.5f + 0.5f);
                normal[l][i + 2] = toByte(nv.z * 0.5f + 0.5f);
                normal[l][i + 3] = 255;
            }
    }
}

private float smoothstep(float a, float b, float x) pure nothrow @nogc {
    float t = (x - a) / (b - a);
    t = t < 0 ? 0 : (t > 1 ? 1 : t);
    return t * t * (3 - 2 * t);
}

private float atan2Approx(float y, float x) pure nothrow @nogc {
    import std.math : atan2;
    return atan2(y, x);
}

private ubyte toByte(float v) pure nothrow @nogc {
    v = v < 0 ? 0 : (v > 1 ? 1 : v);
    return cast(ubyte)(v * 255.0f + 0.5f);
}

unittest {
    auto s = DecalSystem.create(4);
    DecalStyle st;
    st.lifetime = 1.0f;
    st.fadeOut = 1.0f;
    foreach (i; 0 .. 4) s.spawn(Vec3(i, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 0, st);
    assert(s.liveCount == 4 && s.head == 0);
    // Wraparound overwrites the oldest (slot 0).
    immutable slot = s.spawn(Vec3(9, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 1);
    assert(slot == 0 && s.liveCount == 4 && s.ring[0].center.x == 9);
    // Fade then expire: slots 1..3 have lifetime 1 + fade 1; slot 0 is permanent.
    s.update(1.5f);
    assert(s.liveCount == 4 && abs(s.ring[1].gpu.params[1] - 0.5f) < 1e-4f);
    s.update(0.6f);
    assert(s.liveCount == 1 && s.ring[0].alive);
    s.kill(0);
    assert(s.liveCount == 0);
}

unittest {
    float[16] m, inv;
    buildMatrices(Vec3(1, 2, 3), Vec3(0, 1, 0), Vec2(2, 4), 0.5f, 0.3f, m, inv);
    // inv * m == identity on a test point.
    immutable float[3] p = [0.25f, -0.1f, 0.4f];
    float[3] w, back;
    foreach (r; 0 .. 3) w[r] = m[r] * p[0] + m[4 + r] * p[1] + m[8 + r] * p[2] + m[12 + r];
    foreach (r; 0 .. 3) back[r] = inv[r] * w[0] + inv[4 + r] * w[1] + inv[8 + r] * w[2] + inv[12 + r];
    foreach (k; 0 .. 3) assert(abs(back[k] - p[k]) < 1e-4f);
    // Local +Z maps to the surface normal.
    assert(abs(m[9] - 0.5f) < 1e-4f);

    auto s = DecalSystem.create(8);
    s.spawn(Vec3(0, 0, -10), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 0);
    s.spawn(Vec3(0, 0, 50), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 0);
    import engine.math.mat : Mat4;
    auto vp = Mat4.ortho(-5, 5, -5, 5, -20, 20);
    auto f = Frustum.fromViewProj(vp);
    assert(s.gather(f) == 1);
}

unittest {
    // Records go out oldest first, so the newest decal covers the others,
    // also after the ring wrapped around.
    import engine.math.mat : Mat4;
    auto vp = Mat4.ortho(-10, 10, -10, 10, -20, 20);
    auto f = Frustum.fromViewProj(vp);
    auto s = DecalSystem.create(3);
    foreach (layer; 0 .. 5) s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, layer);
    assert(s.gather(f) == 3);
    foreach (i; 0 .. 3) assert(s.visible[i].params[0] == i + 2);
    assert(s.visible[0].params2[3] > 0);
    s.kill(0); // layer 3
    assert(s.gather(f) == 2);
    assert(s.visible[0].params[0] == 2 && s.visible[1].params[0] == 4);
}
