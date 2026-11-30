/// Projected decals (skid marks, impacts, puddles, paint).
///
/// `DecalSystem` is a fixed-capacity POD ring buffer: `spawn` overwrites the
/// oldest decal when full, `update` ages decals and fades them out at the end
/// of their lifetime. World decals can be split into groups with their own
/// ring (quotas); `DecalTrail` lays mitered segments along a path; a style
/// adds parallax (`depthScale`), a UV transform or a cutout hole. Docs:
/// `docs/graphics.md`, "Material decals". World decals (`spawn`) paint whatever is inside their
/// box; object decals (`spawnOn`, `spawnOnWorld`) are bound to a
/// `DecalTarget` and live in the mesh space of the instances drawn with it. `DecalRenderer` uploads the visible ones; they are culled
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

import std.math : abs, cos, floor, sin, sqrt;

import bindings.wgpu;
import engine.core.log;
import engine.core.pod : isPod, Pod;
import engine.gpu.context : GpuContext;
import engine.devtools.profiler : profileZone;
import engine.gpu.clustered : DECAL_RECORD_SIZE;
public import engine.gpu.pipeline : DecalReceiver, DecalTarget;
import engine.gpu.pipeline : DECAL_RANGE_BYTES;
import engine.graphics.texture : Sampler, SamplerDesc, TextureArray, TextureDesc, TextureFilter, TextureWrap;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec2, Vec3;
import engine.scene.camera : Camera;
import engine.scene.scene3d_textured : Scene3DTextured;

@safe:

/// GPU record of one decal (240 bytes, WGSL `DecalData`).
struct DecalInstanceGpu {
    /// Affine: `gather` stores the bounding radius in `model[15]` (WGSL
    /// `model[3].w`), next to the centre, so the cluster cull's sphere test
    /// reads one cache line per decal.
    float[16] model;
    float[16] invModel;
    float[4] tint = [1, 1, 1, 1];
    /// layer, opacity (after fades), angle-fade start (cos), normal strength.
    float[4] params = [0, 1, 0.3f, 1];
    /// roughness, metallic, wetness response, parallax depth along U (UV units,
    /// 0 = off: it gates parallax from a line the shader reads anyway).
    float[4] params2 = [0.8f, 0, 1, 0];
    /// clear coat removal, transmission blocking, normal blend.
    float[3] params3 = [1, 1, 0];
    uint channels = uint.max;
    /// UV scale (xy) and offset (zw).
    float[4] uvXform = [1, 1, 0, 0];
    /// Parallax depth along V in UV units (x), cutout threshold (y, 0 = off),
    /// box edge fade width along X and Y (zw).
    float[4] params5 = [0, 0, 0.08f, 0.08f];
    /// Trail clip in local units: kept where `x + y·lx <= ly <= z + w·lx`
    /// (miter lines through the joints of a `DecalTrail`).
    float[4] params6 = [-0.5f, 0, 0.5f, 0];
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
    /// Parallax occlusion mapping: how deep the height field of the normal map
    /// alpha goes (alpha 1 = surface, 0 = this deep), in the units of `size`.
    /// 0 = off (no cost). It fades out at a distance, once a texel is smaller
    /// than ~4 pixels.
    float depthScale = 0.0f;
    /// Texture coordinates: `uv = base * uvScale + uvOffset`, `base` running
    /// 0..1 over the decal (u along its X, v against its Y). The texture
    /// repeats, so a pattern can continue across decals (tire tread).
    Vec2 uvScale = Vec2(1, 1);
    Vec2 uvOffset = Vec2(0, 0);
    /// Width of the fade towards the box sides along the decal's X and Y, in
    /// local units (0.5 = the centre). 0 = a hard edge, for decals that meet
    /// edge to edge.
    Vec2 edgeFade = Vec2(0.08f, 0.08f);
    /// Cutout: where the decal's alpha (texture × tint × opacity × fades)
    /// reaches this, the surface is discarded and what lies behind shows
    /// through (a hole in glass or sheet metal). 0 = off. Terrain ignores it;
    /// shadow maps do not see the hole.
    float cutout = 0.0f;
    /// World decal group (`DecalSystem.create(groupCapacities)`): each group is
    /// its own ring, so one kind of mark never overwrites another. Out of range
    /// = the last group. Object decals ignore it.
    uint group = 0;
}

struct Decal {
    DecalInstanceGpu gpu;
    Vec3 center;
    float radius = 0;
    float age = 0;
    float lifetime = 0;
    float fadeOut = 0;
    float baseOpacity = 1;
    /// Spawn order (world decals): orders the groups' rings in `gather`.
    ulong seq;
    /// Object decal target id; 0 for a world decal.
    uint target;
    /// World decal group.
    ubyte group;
    bool alive = false;
}

static assert(isPod!Decal);

/// Object decals one target keeps by default: the newest.
enum uint DEFAULT_DECALS_PER_TARGET = 64;

/// World decal groups one system can have.
enum uint MAX_DECAL_GROUPS = 8;

/// One world decal group: a ring over `ring[start .. start + capacity]`.
struct DecalGroup {
    uint start;
    uint capacity;
    /// Next slot to write, relative to `start` (the oldest once full).
    uint head;
    uint live;
}

struct DecalSystem {
    /// World decals, the groups one after the other.
    Pod!Decal[] ring;
    DecalGroup[MAX_DECAL_GROUPS] groups;
    uint groupCount;
    /// Live world decals over every group.
    uint liveCount;
    /// Spawn counter of world decals.
    ulong nextSeq;
    /// Visible instances for this frame (filled by `gather`).
    Pod!DecalInstanceGpu[] visible;
    uint visibleCount;

    /// Object decals (`spawnOn`), in the mesh-local space of their target.
    /// A ring like `ring`: the oldest is overwritten when full.
    Pod!Decal[] objects;
    uint objectHead;
    uint objectLiveCount;
    /// A target keeps its newest decals up to this count; spawning past it
    /// removes the target's oldest.
    uint perTargetLimit = DEFAULT_DECALS_PER_TARGET;
    /// Index = target id (0 is never used).
    Pod!ubyte[] targetUsed;
    Pod!uint[] targetCounts;
    /// Object records grouped by target, newest first, and per target the
    /// index of its first record and its count (filled by `gatherObjects`).
    Pod!DecalInstanceGpu[] objectRecords;
    Pod!(uint[2])[] targetRanges;
    /// An object decal changed since the last `gatherObjects`.
    bool objectsDirty;

    /// `capacity` world decals in one group; `objectCapacity` object decals
    /// shared by up to `maxTargets` targets (both 0 = no object decals).
    static DecalSystem create(uint capacity, uint objectCapacity = 0, uint maxTargets = 0) {
        immutable uint[1] one = [capacity];
        return create(one[], objectCapacity, maxTargets);
    }

    /// World decals in groups (`DecalStyle.group`), one ring each: a full
    /// group overwrites its own oldest decal, never another group's. Keep the
    /// sum at most `MAX_VISIBLE_DECALS` so that no camera drops a decal.
    static DecalSystem create(scope const uint[] groupCapacities, uint objectCapacity = 0, uint maxTargets = 0) {
        assert(groupCapacities.length > 0 && groupCapacities.length <= MAX_DECAL_GROUPS);
        DecalSystem s;
        uint total = 0;
        foreach (g, c; groupCapacities) {
            assert(c > 0);
            s.groups[g] = DecalGroup(total, c, 0, 0);
            total += c;
        }
        s.groupCount = cast(uint) groupCapacities.length;
        s.ring = new Decal[total];
        foreach (g; 0 .. s.groupCount)
            foreach (ref d; s.ring[s.groups[g].start .. s.groups[g].start + s.groups[g].capacity])
                d.group = cast(ubyte) g;
        s.visible = new DecalInstanceGpu[total];
        if (objectCapacity > 0 && maxTargets > 0) {
            s.objects = new Decal[objectCapacity];
            s.objectRecords = new DecalInstanceGpu[objectCapacity];
            s.targetUsed = new ubyte[maxTargets + 1];
            s.targetCounts = new uint[maxTargets + 1];
            s.targetRanges = new uint[2][maxTargets + 1];
        }
        return s;
    }

    /// World decals over every group.
    uint capacity() const pure nothrow @nogc { return cast(uint) ring.length; }
    /// Live world decals of group `g`.
    uint groupLiveCount(uint g) const pure nothrow @nogc { return g < groupCount ? groups[g].live : 0; }
    uint objectCapacity() const pure nothrow @nogc { return cast(uint) objects.length; }
    uint maxTargets() const pure nothrow @nogc {
        return targetUsed.length ? cast(uint) targetUsed.length - 1 : 0;
    }

    /// Spawn a decal on a surface point. `normal` points out of the surface
    /// (projection axis), `size` is the footprint, `depth` the projection
    /// thickness, `rotation` spins it around the normal (radians). Returns
    /// the slot index. Overwrites the oldest decal of `style.group` when full.
    uint spawn(Vec3 position, Vec3 normal, Vec2 size, float depth, float rotation, uint layer,
               DecalStyle style = DecalStyle.init) pure nothrow @nogc {
        immutable slot = place(style);
        auto d = &ring[slot];
        buildMatrices(position, normal, size, depth, rotation, d.gpu.model, d.gpu.invModel);
        finish(*d, position, size, depth, layer, style);
        return slot;
    }

    /// `spawn` with the decal's local +Y (the texture's up, -V) along
    /// `forward` projected on the surface, instead of a rotation: marks that
    /// follow a direction (a tire, a drag, an arrow). `forward` along `normal`
    /// falls back to rotation 0.
    uint spawnAligned(Vec3 position, Vec3 normal, Vec3 forward, Vec2 size, float depth, uint layer,
                      DecalStyle style = DecalStyle.init) pure nothrow @nogc {
        immutable slot = place(style);
        auto d = &ring[slot];
        immutable Z = normal.normalized();
        immutable along = forward - Z * forward.dot(Z);
        if (along.dot(along) < 1e-12f)
            buildMatrices(position, normal, size, depth, 0, d.gpu.model, d.gpu.invModel);
        else {
            immutable Y = along.normalized();
            buildBasis(position, Y.cross(Z), Y, Z, size, depth, d.gpu.model, d.gpu.invModel);
        }
        finish(*d, position, size, depth, layer, style);
        return slot;
    }

    /// Take the next slot of the style's group and reset it.
    private uint place(ref const DecalStyle style) pure nothrow @nogc {
        immutable g = style.group < groupCount ? style.group : groupCount - 1;
        auto grp = &groups[g];
        immutable slot = grp.start + grp.head;
        grp.head = (grp.head + 1) % grp.capacity;
        auto d = &ring[slot];
        if (!d.alive) {
            liveCount++;
            grp.live++;
        }
        *d = Decal.init;
        d.group = cast(ubyte) g;
        d.seq = nextSeq++;
        return slot;
    }

    private static void finish(ref Decal d, Vec3 position, Vec2 size, float depth, uint layer,
                               ref const DecalStyle style) pure nothrow @nogc {
        fill(d, layer, style, size);
        d.center = position;
        d.radius = 0.5f * sqrt(size.x * size.x + size.y * size.y + depth * depth);
    }

    private static void fill(ref Decal d, uint layer, ref const DecalStyle style, Vec2 size) pure nothrow @nogc {
        d.alive = true;
        d.lifetime = style.lifetime;
        d.fadeOut = style.fadeOut > 0 ? style.fadeOut : 0.001f;
        d.baseOpacity = style.opacity;
        d.gpu.tint = style.tint;
        d.gpu.params = [cast(float) layer, style.opacity, style.angleFade, style.normalStrength];
        d.gpu.params2 = [style.roughness, style.metallic, style.wetness, 0];
        d.gpu.params3 = [style.coatRemoval, style.transmissionBlock, style.normalBlend];
        d.gpu.channels = style.channels;
        d.gpu.uvXform = [style.uvScale.x, style.uvScale.y, style.uvOffset.x, style.uvOffset.y];
        d.gpu.params5[1] = style.cutout > 0 ? (style.cutout < 1 ? style.cutout : 1) : 0;
        d.gpu.params5[2] = style.edgeFade.x > 0 ? style.edgeFade.x : 0;
        d.gpu.params5[3] = style.edgeFade.y > 0 ? style.edgeFade.y : 0;
        if (style.depthScale > 0) {
            // In UV units: the record has no size of its own.
            d.gpu.params2[3] = style.depthScale / (size.x > 1e-4f ? size.x : 1e-4f);
            d.gpu.params5[0] = style.depthScale / (size.y > 1e-4f ? size.y : 1e-4f);
        }
    }

    /// Remove a decal.
    void kill(uint slot) pure nothrow @nogc {
        if (slot < ring.length && ring[slot].alive) {
            ring[slot].alive = false;
            liveCount--;
            groups[ring[slot].group].live--;
        }
    }

    /// Remove every world decal of group `g`.
    void clearGroup(uint g) pure nothrow @nogc {
        if (g >= groupCount) return;
        auto grp = &groups[g];
        foreach (ref d; ring[grp.start .. grp.start + grp.capacity]) d.alive = false;
        liveCount -= grp.live;
        grp.live = 0;
        grp.head = 0;
    }

    /// Remove every decal, world and object (targets stay allocated).
    void clear() pure nothrow @nogc {
        foreach (ref d; ring) d.alive = false;
        liveCount = 0;
        foreach (ref grp; groups[0 .. groupCount]) {
            grp.live = 0;
            grp.head = 0;
        }
        foreach (ref d; objects) d.alive = false;
        objectLiveCount = 0;
        objectHead = 0;
        targetCounts[] = 0;
        objectsDirty = true;
    }

    /// Age decals; expired ones are removed, fading ones lose opacity.
    void update(float dt) pure nothrow @nogc {
        foreach (ref d; ring)
            if (d.alive && age(d, dt)) {
                liveCount--;
                groups[d.group].live--;
            }
        foreach (ref d; objects) {
            if (!d.alive) continue;
            immutable fading = d.lifetime > 0 && d.age + dt > d.lifetime;
            if (age(d, dt)) {
                objectLiveCount--;
                targetCounts[d.target]--;
            }
            if (fading) objectsDirty = true;
        }
    }

    /// True when `d` expired (and is no longer alive).
    private static bool age(ref Decal d, float dt) pure nothrow @nogc {
        d.age += dt;
        if (d.lifetime <= 0) return false;
        immutable t = (d.age - d.lifetime) / d.fadeOut;
        if (t >= 1.0f) {
            d.alive = false;
            return true;
        }
        if (t > 0) d.gpu.params[1] = d.baseOpacity * (1.0f - t);
        return false;
    }

    // ---- Object decals -------------------------------------------------

    /// Allocate `count` consecutive targets (one per mesh space: the nodes of
    /// a model, see `ModelInstance.decalTargets`). Null when none are free.
    /// Load time: a linear search.
    DecalTarget createTargets(uint count = 1) pure nothrow @nogc {
        if (count == 0) return DecalTarget.init;
        uint run = 0;
        foreach (id; 1 .. targetUsed.length) {
            run = targetUsed[id] ? 0 : run + 1;
            if (run == count) {
                immutable first = cast(uint)(id + 1 - count);
                targetUsed[first .. id + 1] = 1;
                return DecalTarget(first);
            }
        }
        return DecalTarget.init;
    }

    /// Free targets from `createTargets` and remove their decals. Instances
    /// must not be drawn with them afterwards: a later `createTargets` may
    /// return them again.
    void releaseTargets(DecalTarget first, uint count = 1) pure nothrow @nogc {
        clearTargets(first, count);
        foreach (id; first.id .. first.id + count)
            if (id > 0 && id < targetUsed.length) targetUsed[id] = 0;
    }

    /// Remove every decal of a target at once (a repaired car, a shattered window).
    void clearTarget(DecalTarget target) pure nothrow @nogc { clearTargets(target, 1); }

    /// `clearTarget` on `count` consecutive targets (a whole model).
    void clearTargets(DecalTarget first, uint count) pure nothrow @nogc {
        if (first.isNull()) return;
        foreach (ref d; objects) {
            if (!d.alive || d.target < first.id || d.target - first.id >= count) continue;
            d.alive = false;
            objectLiveCount--;
            targetCounts[d.target]--;
            objectsDirty = true;
        }
    }

    /// Live decals of a target.
    uint countOn(DecalTarget target) const pure nothrow @nogc {
        return target.id < targetCounts.length ? targetCounts[target.id] : 0;
    }

    /**
     * Spawn a decal bound to `target`, with position, normal and size in the
     * target's mesh-local space (the bind pose of a skinned mesh). It moves,
     * animates and deforms with every instance drawn with that target, and
     * paints nothing else. Returns the slot in `objects`, or `uint.max` when
     * the target is not allocated or the system has no object decals.
     */
    uint spawnOn(DecalTarget target, Vec3 position, Vec3 normal, Vec2 size, float depth, float rotation,
                 uint layer, DecalStyle style = DecalStyle.init) pure nothrow @nogc {
        float[16] model = void, inv = void;
        buildMatrices(position, normal, size, depth, rotation, model, inv);
        return placeObject(target, model, inv, layer, style, size);
    }

    /**
     * `spawnOn` from a world-space hit. `targetWorld` maps the target's mesh
     * space to the world at the time of the hit: the instance's model matrix,
     * or for a skinned mesh `model * palette[joint]` of the bone that was hit
     * (the palette passed to `drawSkinned`). Size and depth are in world units.
     */
    uint spawnOnWorld(DecalTarget target, Mat4 targetWorld, Vec3 position, Vec3 normal, Vec2 size,
                      float depth, float rotation, uint layer, DecalStyle style = DecalStyle.init) pure nothrow @nogc {
        Mat4 world, worldInv;
        buildMatrices(position, normal, size, depth, rotation, world.m, worldInv.m);
        immutable local = targetWorld.inverse() * world;
        immutable localInv = worldInv * targetWorld;
        return placeObject(target, local.m, localInv.m, layer, style, size);
    }

    /// Remove one object decal (`spawnOn`'s slot).
    void killObject(uint slot) pure nothrow @nogc {
        if (slot >= objects.length || !objects[slot].alive) return;
        objects[slot].alive = false;
        objectLiveCount--;
        targetCounts[objects[slot].target]--;
        objectsDirty = true;
    }

    private uint placeObject(DecalTarget target, ref const float[16] model, ref const float[16] inv,
                             uint layer, ref const DecalStyle style, Vec2 size) pure nothrow @nogc {
        if (objects.length == 0 || target.isNull() || target.id >= targetUsed.length || !targetUsed[target.id])
            return uint.max;
        immutable limit = perTargetLimit > 0 ? perTargetLimit : 1;
        if (targetCounts[target.id] >= limit) killOldestOn(target.id);
        immutable slot = objectHead;
        objectHead = (objectHead + 1) % cast(uint) objects.length;
        auto d = &objects[slot];
        if (d.alive) {
            objectLiveCount--;
            targetCounts[d.target]--;
        }
        *d = Decal.init;
        d.gpu.model = model;
        d.gpu.invModel = inv;
        fill(*d, layer, style, size);
        d.target = target.id;
        objectLiveCount++;
        targetCounts[target.id]++;
        objectsDirty = true;
        return slot;
    }

    /// The ring runs oldest first from `objectHead`.
    private void killOldestOn(uint id) pure nothrow @nogc {
        foreach (i; 0 .. objects.length) {
            immutable slot = cast(uint)((objectHead + i) % objects.length);
            if (objects[slot].alive && objects[slot].target == id) {
                killObject(slot);
                return;
            }
        }
    }

    /**
     * Rebuild `objectRecords` and `targetRanges` when an object decal changed
     * since the last call; returns false otherwise. Each target's records are
     * contiguous and newest first; its range is `[base + first, count]`,
     * `base` being the index of the first object record in the GPU buffer.
     */
    bool gatherObjects(uint base) pure nothrow @nogc {
        if (!objectsDirty) return false;
        objectsDirty = false;
        // The count of each range doubles as its fill cursor.
        uint next = 0;
        foreach (id; 0 .. targetRanges.length) {
            targetRanges[id] = [base + next, 0];
            next += targetCounts[id];
        }
        // Newest first: walk the ring backwards from the last spawn.
        immutable n = objects.length;
        foreach (i; 0 .. n) {
            immutable slot = (objectHead + n - 1 - i) % n;
            if (!objects[slot].alive) continue;
            immutable t = objects[slot].target;
            objectRecords[targetRanges[t][0] - base + targetRanges[t][1]++] = objects[slot].gpu;
        }
        return true;
    }

    /// Fill `visible` with the decals intersecting `view`, oldest first (a later
    /// record covers an earlier one). Returns the count.
    uint gather(ref const Frustum view) pure nothrow @nogc {
        uint n = 0;
        void put(ref const Decal d) {
            if (!view.intersectsSphere(d.center, d.radius)) return;
            visible[n] = d.gpu;
            visible[n++].model[15] = d.radius; // cluster culling pretest
        }
        if (groupCount == 1) {
            // From `head`: the oldest slot first, so a higher index is a newer decal.
            immutable head = groups[0].head;
            foreach (i; 0 .. ring.length) {
                auto d = &ring[(head + i) % ring.length];
                if (d.alive) put(*d);
            }
        } else {
            // Merge the group rings, each oldest first from its head, by spawn order.
            uint[MAX_DECAL_GROUPS] seen; // per group: slots consumed from its head
            const(Decal)* next(uint g) {
                auto grp = &groups[g];
                while (seen[g] < grp.capacity) {
                    auto d = &ring[grp.start + (grp.head + seen[g]) % grp.capacity];
                    if (d.alive) return d;
                    seen[g]++;
                }
                return null;
            }
            for (;;) {
                const(Decal)* oldest;
                uint from;
                foreach (g; 0 .. groupCount) {
                    auto d = next(g);
                    if (d !is null && (oldest is null || d.seq < oldest.seq)) {
                        oldest = d;
                        from = g;
                    }
                }
                if (oldest is null) break;
                put(*oldest);
                seen[from]++;
            }
        }
        visibleCount = n;
        return n;
    }
}

/**
 * A continuous mark along a path (tire trail, drag mark, paint line), built
 * from world decals. Feed it the contact point every frame with `add`; once
 * the point moved `minSegment`, it spawns a segment from the last point.
 *
 * - The texture runs along the path: `v = -distance / tileLength` (it
 *   repeats), `u` across `width`. Its top faces the direction of travel.
 * - Segments meet on the bisector of each joint: their boxes extend past the
 *   ends and the shader clips them by the miter lines, so a curve has no gap
 *   on the outside and no double cover on the inside. The joint of the last
 *   segment is set when the next one arrives.
 * - A turn sharper than `maxTurn` between segments, or `end()`, starts a new
 *   trail (square ends). POD: keep one per wheel in game state.
 *
 *   DecalTrail t;
 *   t.width = 0.25f; t.tileLength = 0.6f; t.layer = TREAD; t.style.group = 0;
 *   // each frame while the wheel skids:  t.add(decals, contact, groundNormal);
 *   // when it stops skidding:            t.end();
 */
struct DecalTrail {
    /// Across the path, in world units.
    float width = 0.3f;
    /// Projection depth of each segment box.
    float depth = 0.3f;
    /// Path length one copy of the texture covers.
    float tileLength = 1.0f;
    /// Distance the point moves before a segment is added.
    float minSegment = 0.25f;
    /// Largest turn between two segments that still joins them, in radians
    /// (at most pi/2: the boxes extend `width / 2` past their ends).
    float maxTurn = 1.5707964f;
    uint layer;
    /// Style of every segment; `uvScale`, `uvOffset` and `edgeFade.y` are set
    /// by the trail.
    DecalStyle style;

    private Vec3 last, lastNormal, lastDir, lastX;
    private float distance = 0;
    private float lastBoxLength = 0;
    private ulong lastSeq;
    private uint lastSlot;
    private bool hasPoint, hasSegment;

    /// Next `add` starts a new trail.
    void end() pure nothrow @nogc {
        hasPoint = false;
        hasSegment = false;
    }

    /// Add a path point. Returns the slot of the segment it spawned, or
    /// `uint.max` when the point is the first one or too close to the last.
    uint add(ref DecalSystem sys, Vec3 point, Vec3 normal) pure nothrow @nogc {
        immutable n = normal.normalized();
        if (!hasPoint) {
            last = point;
            lastNormal = n;
            hasPoint = true;
            return uint.max;
        }
        immutable Z = (n + lastNormal).normalized();
        immutable step = point - last;
        // Travel on the surface plane.
        immutable along = step - Z * step.dot(Z);
        immutable len = sqrt(along.dot(along));
        if (len < minSegment || len < 1e-5f) return uint.max;
        immutable Y = along * (1.0f / len);
        immutable X = Y.cross(Z);
        immutable w = width > 1e-4f ? width : 1e-4f;
        // Room for a miter of up to 90 degrees per joint.
        immutable ext = 0.5f * w;
        immutable boxLength = len + 2 * ext;
        immutable yEnd = 0.5f * len / boxLength;

        float kStart = 0;
        immutable turnCap = maxTurn < 1.5707964f ? maxTurn : 1.5707964f;
        if (hasSegment && lastDir.dot(Y) >= cos(turnCap)) {
            // The joint's miter line is normal to the bisector of the two directions.
            immutable m = (lastDir + Y).normalized();
            kStart = -w * m.dot(X) / (boxLength * m.dot(Y));
            // Close the previous segment on the same line, if it is still there.
            if (lastSlot < sys.ring.length && sys.ring[lastSlot].alive && sys.ring[lastSlot].seq == lastSeq) {
                immutable my = m.dot(lastDir);
                sys.ring[lastSlot].gpu.params6[3] = -w * m.dot(lastX) / (lastBoxLength * my);
            }
        } else if (hasSegment) {
            distance = 0; // a sharp turn: a new trail from here
        }

        DecalStyle st = style;
        st.edgeFade = Vec2(style.edgeFade.x, 0);
        // v = -distance / tileLength over the box, wrapped (the texture repeats).
        immutable t = tileLength > 1e-4f ? tileLength : 1e-4f;
        immutable off = -(distance + 0.5f * boxLength + 0.5f * len) / t;
        st.uvScale = Vec2(style.uvScale.x, boxLength / t);
        st.uvOffset = Vec2(style.uvOffset.x, off - floor(off));
        immutable centre = (last + point) * 0.5f;
        immutable slot = sys.spawnAligned(centre, Z, Y, Vec2(w, boxLength), depth, layer, st);
        sys.ring[slot].gpu.params6 = [-yEnd, kStart, yEnd, 0];

        distance += len;
        if (distance > t * 1024) distance -= floor(distance / t) * t; // keep float precision
        last = point;
        lastNormal = n;
        lastDir = Y;
        lastX = X;
        lastBoxLength = boxLength;
        lastSlot = slot;
        lastSeq = sys.ring[slot].seq;
        hasSegment = true;
        return slot;
    }
}

static assert(isPod!DecalTrail);

unittest {
    // A straight trail: segments abut, the texture runs on (v = -distance / tile).
    auto s = DecalSystem.create(16);
    DecalTrail t;
    t.width = 0.2f;
    t.tileLength = 0.8f;
    t.minSegment = 0.5f;
    assert(t.add(s, Vec3(0, 0, 0), Vec3(0, 1, 0)) == uint.max);
    assert(t.add(s, Vec3(0.3f, 0, 0), Vec3(0, 1, 0)) == uint.max); // too close
    immutable a = t.add(s, Vec3(1, 0, 0), Vec3(0, 1, 0));
    immutable b = t.add(s, Vec3(2, 0, 0), Vec3(0, 1, 0));
    assert(a != uint.max && b != uint.max && s.liveCount == 2);
    // Box 1.2 long (0.1 past each end), clipped to the segment, no slope.
    foreach (slot; [a, b]) {
        immutable g = s.ring[slot].gpu;
        assert(abs(g.params6[0] + 0.5f / 1.2f) < 1e-5f && abs(g.params6[2] - 0.5f / 1.2f) < 1e-5f);
        assert(abs(g.params6[1]) < 1e-6f && abs(g.params6[3]) < 1e-6f);
        assert(abs(g.uvXform[1] - 1.2f / 0.8f) < 1e-5f && g.params5[3] == 0);
    }
    // v at a path point is -distance / tile (mod 1), in both segments.
    float vAt(uint slot, float x) {
        // Local y of world x along +X (local +Y = travel), base v = 0.5 - y.
        Mat4 inv;
        inv.m = s.ring[slot].gpu.invModel;
        import engine.math.vec : Vec4;
        immutable ly = (inv * Vec4(x, 0, 0, 1)).y;
        immutable g = s.ring[slot].gpu;
        immutable v = (0.5f - ly) * g.uvXform[1] + g.uvXform[3];
        return v - floor(v);
    }
    foreach (x; [0.1f, 0.5f, 0.99f])
        assert(abs(vAt(a, x) - ((-x / 0.8f) - floor(-x / 0.8f))) < 1e-4f);
    foreach (x; [1.01f, 1.5f, 1.9f])
        assert(abs(vAt(b, x) - ((-x / 0.8f) - floor(-x / 0.8f))) < 1e-4f);

    // A 30-degree turn: both segments clip on the same bisector line.
    immutable c = t.add(s, Vec3(2 + cos(0.5236f), 0, sin(0.5236f)), Vec3(0, 1, 0));
    immutable kEnd = s.ring[b].gpu.params6[3], kStart = s.ring[c].gpu.params6[1];
    assert(abs(kEnd) > 1e-3f && abs(kStart) > 1e-3f);
    // The joint (2, 0, 0) offset across the path by `d` lies on both clip lines.
    bool onClip(uint slot, Vec3 p, bool start) {
        Mat4 inv;
        inv.m = s.ring[slot].gpu.invModel;
        import engine.math.vec : Vec4;
        immutable l = inv * Vec4(p.x, p.y, p.z, 1);
        immutable g = s.ring[slot].gpu.params6;
        immutable lineY = start ? g[0] + g[1] * l.x : g[2] + g[3] * l.x;
        return abs(l.y - lineY) < 1e-4f;
    }
    // Bisector direction at the joint, across the path.
    immutable m = (Vec3(1, 0, 0) + Vec3(cos(0.5236f), 0, sin(0.5236f))).normalized();
    immutable across = m.cross(Vec3(0, 1, 0)).normalized();
    foreach (d; [-0.08f, 0.08f]) {
        immutable p = Vec3(2, 0, 0) + across * d;
        assert(onClip(b, p, false) && onClip(c, p, true));
    }
    // A sharp turn starts a new trail: square joints.
    immutable e = t.add(s, Vec3(2 + cos(0.5236f), 0, sin(0.5236f) + 1), Vec3(0, 1, 0));
    immutable f = t.add(s, Vec3(2 + cos(0.5236f), 0, sin(0.5236f)), Vec3(0, 1, 0)); // 180 degrees
    assert(abs(s.ring[f].gpu.params6[1]) < 1e-6f && abs(s.ring[e].gpu.params6[3]) < 1e-6f);
    // end(): the next point starts a new trail.
    t.end();
    assert(t.add(s, Vec3(0, 0, 5), Vec3(0, 1, 0)) == uint.max);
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
    buildBasis(pos, X, Z.cross(X), Z, size, depth, model, inv);
}

/// `buildMatrices` from an orthonormal basis (X, Y, Z = normal, right-handed).
void buildBasis(Vec3 pos, Vec3 X, Vec3 Y, Vec3 Z, Vec2 size, float depth,
                out float[16] model, out float[16] inv) pure nothrow @nogc {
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
    /// Per target: first object record and count (`DecalSystem.targetRanges`).
    private WGPUBuffer rangeBuf;
    private uint objectCapacity, maxTargets;
    private bool objectsUploaded, warnedObjects;
    /// A normal layer holds a height field (alpha < 255): shaders get parallax.
    private bool parallax;

    @disable this(this);

    /// `albedoLayers` (RGBA, alpha = coverage) and `normalLayers` are
    /// `size²` RGBA8 each. `capacity` must be ≥ the system capacity; one camera
    /// shows at most `MAX_VISIBLE_DECALS` of them (the newest).
    /// `srgbAlbedo` marks the albedo RGB as sRGB color (coverage alpha stays linear).
    /// `ormLayers` (optional, same count and size) give per-texel occlusion,
    /// roughness and metalness; without them the style values apply as they are.
    /// `objectCapacity` and `maxTargets` must be ≥ those of the `DecalSystem`
    /// for its object decals to show (0 = world decals only).
    static DecalRenderer create(ref GpuContext gpu, ref Scene3DTextured scene,
                                scope const(ubyte)[][] albedoLayers, scope const(ubyte)[][] normalLayers,
                                uint size, uint capacity, bool srgbAlbedo = false,
                                scope const(ubyte)[][] ormLayers = null,
                                uint objectCapacity = 0, uint maxTargets = 0) @trusted {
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
        r.parallax = hasHeight(normalLayers);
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
        // Repeat: `uvScale` / `uvOffset` tile a pattern across decals. The box
        // edge fade hides the opposite border on decals that do not tile.
        r.sampler = Sampler.create(gpu, SamplerDesc(TextureFilter.linear, TextureWrap.repeat, 4));

        r.recordCapacity = capacity;
        r.objectCapacity = maxTargets > 0 ? objectCapacity : 0;
        r.maxTargets = r.objectCapacity > 0 ? maxTargets : 0;
        // World records first, then the object records.
        WGPUBufferDescriptor bd;
        bd.size = (cast(ulong) capacity + r.objectCapacity) * DecalInstanceGpu.sizeof;
        bd.usage = WGPUBufferUsage.storage | WGPUBufferUsage.copyDst;
        r.recordBuf = wgpuDeviceCreateBuffer(r.device, &bd);
        // Zeroed at creation: no target has decals.
        bd.size = (r.maxTargets + 1UL) * DECAL_RANGE_BYTES;
        r.rangeBuf = wgpuDeviceCreateBuffer(r.device, &bd);
        info("Decal renderer: ", albedoLayers.length, " layers ", size, "², capacity ", capacity,
             ", object decals ", r.objectCapacity, " over ", r.maxTargets, " targets", r.parallax ? ", parallax" : "");
        return r;
    }

    /// Bind the decals to `scene`, which must not move afterwards.
    void attach(ref Scene3DTextured scene) @trusted {
        this.scene = &scene;
        scene.setDecalResources(recordBuf, (cast(ulong) recordCapacity + objectCapacity) * DecalInstanceGpu.sizeof,
                                rangeBuf, (maxTargets + 1UL) * DECAL_RANGE_BYTES,
                                albedo.view, normal.view, orm.view, sampler.sampler, parallax);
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
        updateObjects(sys);
    }

    /// Upload the object decals and the target ranges, only when they changed.
    private void updateObjects(ref DecalSystem sys) nothrow @nogc @trusted {
        if (sys.objectCapacity == 0) return;
        if (sys.objectCapacity > objectCapacity || sys.maxTargets > maxTargets) {
            if (!warnedObjects)
                warn("DecalRenderer: the DecalSystem has ", sys.objectCapacity, " object decals over ",
                     sys.maxTargets, " targets; this renderer holds ", objectCapacity, " over ", maxTargets);
            warnedObjects = true;
            return;
        }
        if (!objectsUploaded) sys.objectsDirty = true;
        if (!sys.gatherObjects(recordCapacity)) return;
        objectsUploaded = true;
        if (sys.objectLiveCount > 0)
            wgpuQueueWriteBuffer(queue, recordBuf, cast(ulong) recordCapacity * DecalInstanceGpu.sizeof,
                                 sys.objectRecords.ptr, sys.objectLiveCount * DecalInstanceGpu.sizeof);
        wgpuQueueWriteBuffer(queue, rangeBuf, 0, sys.targetRanges.ptr, sys.targetRanges.length * DECAL_RANGE_BYTES);
    }

    void detach() nothrow @nogc {
        if (scene !is null) scene.setDecalResources(null, 0, null, 0, null, null, null, null);
        scene = null;
    }

    void destroy() nothrow @nogc @trusted {
        detach();
        if (recordBuf !is null) { wgpuBufferRelease(recordBuf); recordBuf = null; }
        if (rangeBuf !is null) { wgpuBufferRelease(rangeBuf); rangeBuf = null; }
        albedo.destroy();
        normal.destroy();
        orm.destroy();
        sampler.destroy();
    }
}

/// A normal layer has a height field when one alpha is below 255.
private bool hasHeight(scope const(ubyte)[][] layers) pure nothrow @nogc {
    foreach (l; layers)
        for (size_t i = 3; i < l.length; i += 4)
            if (l[i] != 255) return true;
    return false;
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
        decalNormalFromHeight(hgt, size, 4.0f, normal[l]);
    }
}

/**
 * Decal normal map from a height field (`size²` floats, row 0 = the top of the
 * texture, which the decal maps to its local +Y). Writes RGBA8 into `rgba`:
 * RGB the tangent-space normal (X right, Y up), alpha the height remapped to
 * 0..1 over the layer's range (1 = highest; a flat field gives 1).
 * `strength` scales the height difference across one texel.
 */
void decalNormalFromHeight(scope const(float)[] height, uint size, float strength,
                           scope ubyte[] rgba) pure nothrow @nogc {
    assert(height.length >= cast(size_t) size * size && rgba.length >= cast(size_t) size * size * 4);
    float lo = float.max, hi = -float.max;
    foreach (h; height[0 .. size * size]) {
        lo = h < lo ? h : lo;
        hi = h > hi ? h : hi;
    }
    immutable range = hi - lo;
    foreach (y; 0 .. size)
        foreach (x; 0 .. size) {
            immutable hl = height[y * size + (x > 0 ? x - 1 : x)], hr = height[y * size + (x + 1 < size ? x + 1 : x)];
            immutable hd = height[(y > 0 ? y - 1 : y) * size + x], hu = height[(y + 1 < size ? y + 1 : y) * size + x];
            // A normal leans away from the higher side. +Y is up, towards row 0.
            immutable nv = Vec3((hl - hr) * strength, (hu - hd) * strength, 1).normalized();
            immutable i = (y * size + x) * 4;
            rgba[i] = toByte(nv.x * 0.5f + 0.5f);
            rgba[i + 1] = toByte(nv.y * 0.5f + 0.5f);
            rgba[i + 2] = toByte(nv.z * 0.5f + 0.5f);
            rgba[i + 3] = range > 1e-12f ? toByte((height[y * size + x] - lo) / range) : 255;
        }
}

unittest {
    // A bowl (lowest at the centre): every side leans towards the centre.
    enum uint N = 16;
    float[N * N] h;
    foreach (y; 0 .. N)
        foreach (x; 0 .. N) {
            immutable u = (x + 0.5f) / N * 2 - 1, v = (y + 0.5f) / N * 2 - 1;
            h[y * N + x] = u * u + v * v;
        }
    ubyte[N * N * 4] n;
    decalNormalFromHeight(h[], N, 4.0f, n[]);
    size_t px(uint x, uint y) { return (y * N + x) * 4; }
    // Upper half (local +Y, small rows): leans down (-Y), green < 128.
    assert(n[px(N / 2, 2) + 1] < 120 && n[px(N / 2, N - 3) + 1] > 136);
    // Right half leans left (-X), red < 128.
    assert(n[px(N - 3, N / 2)] < 120 && n[px(2, N / 2)] > 136);
    // Height in alpha: the centre is the lowest, the corners the highest.
    assert(n[px(N / 2, N / 2) + 3] < 10 && n[px(0, 0) + 3] > 245);
    // Flat field: straight up, alpha 1.
    h[] = 0.3f;
    decalNormalFromHeight(h[], N, 4.0f, n[]);
    assert(n[px(3, 3)] == 128 && n[px(3, 3) + 1] == 128 && n[px(3, 3) + 3] == 255);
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
    assert(s.liveCount == 4 && s.groups[0].head == 0);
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
    assert(s.visible[0].model[15] > 0);
    s.kill(0); // layer 3
    assert(s.gather(f) == 2);
    assert(s.visible[0].params[0] == 2 && s.visible[1].params[0] == 4);
}

unittest {
    // spawnAligned: local +Y follows `forward` on the plane, X = Y × normal;
    // the UV transform and edge fades reach the record.
    auto s = DecalSystem.create(2);
    DecalStyle st;
    st.uvScale = Vec2(0.5f, 3);
    st.uvOffset = Vec2(0.25f, 1.5f);
    st.edgeFade = Vec2(0, 0.1f);
    immutable slot = s.spawnAligned(Vec3(1, 0, 0), Vec3(0, 1, 0), Vec3(0, 0.7f, -2), Vec2(2, 4), 0.5f, 0, st);
    immutable m = s.ring[slot].gpu.model;
    assert(abs(m[0] - 2) < 1e-5f && abs(m[2]) < 1e-5f);      // X = +X world, size 2
    assert(abs(m[6] + 4) < 1e-5f && abs(m[4]) < 1e-5f);      // Y = -Z world, size 4
    assert(abs(m[9] - 0.5f) < 1e-5f);                        // Z = normal, depth
    assert(s.ring[slot].gpu.uvXform == [0.5f, 3, 0.25f, 1.5f]);
    assert(s.ring[slot].gpu.params5[2] == 0 && abs(s.ring[slot].gpu.params5[3] - 0.1f) < 1e-6f);
    // Along the normal: rotation 0.
    immutable up = s.spawnAligned(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0);
    float[16] ref0, inv0;
    buildMatrices(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, ref0, inv0);
    assert(s.ring[up].gpu.model == ref0);
}

unittest {
    // Groups: a full group overwrites its own oldest decal, never another's.
    immutable uint[2] caps = [3, 2];
    auto s = DecalSystem.create(caps[], 0, 0);
    assert(s.capacity == 5 && s.groupCount == 2);
    DecalStyle shot, tire;
    shot.group = 1;
    s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 100, shot); // shot A
    s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 101, shot); // shot B
    foreach (layer; 0 .. 10)
        s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, layer, tire);
    assert(s.groupLiveCount(0) == 3 && s.groupLiveCount(1) == 2 && s.liveCount == 5);
    // Records go out by spawn order across groups: the shots first, then tires 7, 8, 9.
    import engine.math.mat : Mat4;
    auto f = Frustum.fromViewProj(Mat4.ortho(-10, 10, -10, 10, -20, 20));
    assert(s.gather(f) == 5);
    static immutable float[5] order = [100, 101, 7, 8, 9];
    foreach (i, l; order) assert(s.visible[i].params[0] == l);
    // A third shot replaces shot A only; a new tire mark lands after it.
    s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 102, shot);
    s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 10, tire);
    assert(s.gather(f) == 5);
    static immutable float[5] order2 = [101, 8, 9, 102, 10];
    foreach (i, l; order2) assert(s.visible[i].params[0] == l);
    // Out-of-range group: the last one. kill and clearGroup keep the counts.
    DecalStyle far;
    far.group = 7;
    immutable slot = s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 103, far);
    assert(slot >= 3 && s.groupLiveCount(1) == 2);
    s.kill(slot);
    assert(s.groupLiveCount(1) == 1 && s.liveCount == 4);
    s.clearGroup(0);
    assert(s.groupLiveCount(0) == 0 && s.liveCount == 1 && s.gather(f) == 1);
    // Expiry counts per group too.
    DecalStyle brief = tire;
    brief.lifetime = 0.1f;
    brief.fadeOut = 0.1f;
    s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 11, brief);
    s.update(1);
    assert(s.groupLiveCount(0) == 0 && s.liveCount == 1);
    s.clear();
    assert(s.liveCount == 0 && s.groupLiveCount(1) == 0);
}

unittest {
    // Parallax depth goes to the record in UV units per axis; off by default.
    auto s = DecalSystem.create(2, 2, 1);
    DecalStyle st;
    immutable plain = s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(2, 4), 1, 0, 0, st);
    assert(s.ring[plain].gpu.params2[3] == 0 && s.ring[plain].gpu.params5[0] == 0);
    st.depthScale = 0.1f;
    immutable deep = s.spawn(Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(2, 4), 1, 0, 0, st);
    assert(abs(s.ring[deep].gpu.params2[3] - 0.05f) < 1e-6f && abs(s.ring[deep].gpu.params5[0] - 0.025f) < 1e-6f);
    immutable t = s.createTargets();
    immutable obj = s.spawnOn(t, Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(0.5f, 0.5f), 0.2f, 0, 0, st);
    assert(abs(s.objects[obj].gpu.params2[3] - 0.2f) < 1e-6f);
}

unittest {
    // Targets: consecutive runs, reuse after release, none when full.
    auto s = DecalSystem.create(4, 8, 5);
    immutable a = s.createTargets(2), b = s.createTargets(2);
    assert(a.id == 1 && b.id == 3);
    assert(s.createTargets(2).isNull());
    s.releaseTargets(a, 2);
    assert(s.createTargets(1).id == 1);
    // Nothing spawns on an unallocated target, or without object storage.
    assert(s.spawnOn(DecalTarget(2), Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 0) == uint.max);
    auto worldOnly = DecalSystem.create(4);
    assert(worldOnly.spawnOn(DecalTarget(1), Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 0) == uint.max);
}

unittest {
    // Per-target limit and ring overwrite keep the counts right; records come
    // out grouped by target, newest first, at `base`.
    auto s = DecalSystem.create(4, 6, 3);
    s.perTargetLimit = 2;
    immutable t1 = s.createTargets(), t2 = s.createTargets();
    void put(DecalTarget t, uint layer) { s.spawnOn(t, Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, layer); }
    put(t1, 10);
    put(t1, 11);
    put(t1, 12); // over the limit: layer 10 goes
    put(t2, 20);
    assert(s.countOn(t1) == 2 && s.countOn(t2) == 1 && s.objectLiveCount == 3);
    assert(s.gatherObjects(100));
    assert(!s.gatherObjects(100)); // unchanged
    assert(s.targetRanges[t1.id] == [100, 2] && s.targetRanges[t2.id] == [102, 1]);
    assert(s.objectRecords[0].params[0] == 12 && s.objectRecords[1].params[0] == 11);
    assert(s.objectRecords[2].params[0] == 20);
    // Ring of 6: three more spawns overwrite the oldest live slots.
    put(t2, 21);
    put(t2, 22); // limit: 20 goes
    put(t1, 13); // limit: 11 goes
    put(t2, 23); // limit: 21 goes
    assert(s.countOn(t1) == 2 && s.countOn(t2) == 2 && s.objectLiveCount == 4);
    assert(s.gatherObjects(0));
    assert(s.objectRecords[0].params[0] == 13 && s.objectRecords[1].params[0] == 12);
    assert(s.objectRecords[2].params[0] == 23 && s.objectRecords[3].params[0] == 22);
    // Fading marks the list dirty; expiry and clearTarget update the counts.
    s.clearTarget(t1);
    assert(s.countOn(t1) == 0 && s.objectLiveCount == 2 && s.gatherObjects(0));
    assert(s.targetRanges[t1.id][1] == 0 && s.targetRanges[t2.id] == [0, 2]);
    DecalStyle st;
    st.lifetime = 1;
    st.fadeOut = 1;
    s.spawnOn(t1, Vec3(0, 0, 0), Vec3(0, 1, 0), Vec2(1, 1), 1, 0, 30, st);
    assert(s.gatherObjects(0));
    s.update(0.5f);
    assert(!s.gatherObjects(0));
    s.update(1.0f);
    assert(s.gatherObjects(0) && s.countOn(t1) == 1);
    s.update(1.0f);
    assert(s.countOn(t1) == 0 && s.objectLiveCount == 2);
    s.clear();
    assert(s.objectLiveCount == 0 && s.countOn(t2) == 0);
}

unittest {
    // spawnOnWorld stores the decal in the target's space: the hit point maps
    // to the decal centre wherever the target is drawn later.
    import engine.math.vec : Vec4;
    auto s = DecalSystem.create(4, 4, 1);
    immutable t = s.createTargets();
    immutable atHit = Mat4.translation(3, 1, -2) * Mat4.rotationY(0.7f) * Mat4.scaling(2, 2, 2);
    immutable slot = s.spawnOnWorld(t, atHit, Vec3(3.5f, 1, -2), Vec3(0, 1, 0), Vec2(1, 1), 0.5f, 0, 0);
    Mat4 inv;
    inv.m = s.objects[slot].gpu.invModel;
    immutable hitLocal = atHit.inverse() * Vec4(3.5f, 1, -2, 1);
    immutable centre = inv * hitLocal;
    assert(abs(centre.x) < 1e-4f && abs(centre.y) < 1e-4f && abs(centre.z) < 1e-4f);
    // model * inv is the identity.
    Mat4 model;
    model.m = s.objects[slot].gpu.model;
    immutable id = model * inv;
    foreach (i; 0 .. 16) assert(abs(id.m[i] - Mat4.identity().m[i]) < 1e-4f);
}
