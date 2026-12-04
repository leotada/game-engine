/// Fluent code-first ECS entity and scene builder (`WorldBuilder` / `EntityBuilder`).
///
/// Works with `SceneWorld` and `RuntimeWorld`. In dev builds, `spawn()` records
/// `SourceOrigin(file, line)` provenance on spawned entities for the World Oracle (AI-4).
module engine.runtime.builder;

import std.math : abs;

import engine.core.log : warn;
import engine.core.strings : StringId;
import engine.ecs.store : EntityId, noEntity;
import engine.graphics.arch_shape_spec :
    ArchShapeSpec, archShapeSpecHalfExtents, formatArchShapeUri,
    makeArchSpec, makeBeveledBoxSpec, makeHollowRoomSpec, makePillarSpec,
    makeRampSpec, makeStairsSpec;
import engine.graphics.material_params : MaterialParams;
import engine.graphics.material_presets : materialPresetByName;
import engine.math.mat : Mat4;
import engine.math.quat : Quat;
import engine.math.vec : Vec3;
import engine.runtime.components :
    Camera3D, MaterialOverride, Name, Parent, PhysicsBody, PhysicsMotion,
    PhysicsShapeKind, SourceOrigin, Visual, VisualKind, defaultHalfExtents,
    materialOverrideFromParams;
import engine.scene.graph : Transform;
import engine.scene.light : Light, LightType;

@safe:

debug {
    private enum bool defaultRecordSourceOrigin = true;
} else {
    private enum bool defaultRecordSourceOrigin = false;
}

/// Construct a fluent `WorldBuilder` borrowing `world`.
WorldBuilder!W worldBuilder(W)(return ref W world, bool recordOrigin = defaultRecordSourceOrigin) @trusted {
    return WorldBuilder!W(&world, recordOrigin);
}

/// Fluent entity spawner over a `SceneWorld` or `RuntimeWorld`.
struct WorldBuilder(W) {
    private W* _world;
    bool recordOrigin = defaultRecordSourceOrigin;

    /// Spawn a new entity with `Transform.init`, optional `Name`, and optional `SourceOrigin`.
    EntityBuilder!W spawn(string name = "", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        assert(_world !is null, "WorldBuilder: world is null");
        immutable id = _world.spawn();
        _world.set(id, Transform.init);
        if (name.length > 0) {
            static if (__traits(compiles, _world.set(id, Name.init)))
                _world.set(id, Name(_world.strings.intern(name)));
        }
        if (recordOrigin && file.length > 0) {
            static if (__traits(compiles, _world.set(id, SourceOrigin.init)))
                _world.set(id, SourceOrigin(_world.strings.intern(file), line));
        }
        return EntityBuilder!W(_world, id, recordOrigin);
    }

    /// Wrap an existing entity id in an `EntityBuilder`.
    EntityBuilder!W edit(EntityId id) return scope @trusted {
        assert(_world !is null, "WorldBuilder: world is null");
        return EntityBuilder!W(_world, id, recordOrigin);
    }

    /// Spawn a camera entity (`Transform` + `Camera3D`).
    EntityBuilder!W spawnCamera(string name = "camera", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        auto eb = spawn(name, file, line);
        Camera3D cam;
        cam.current = 1;
        _world.set(eb.id, cam);
        return eb;
    }

    /// Spawn a directional light entity (`Transform` + `Light`).
    EntityBuilder!W spawnDirLight(string name = "sun", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        auto eb = spawn(name, file, line);
        Light l;
        l.type = LightType.directional;
        l.intensity = 1.0f;
        _world.set(eb.id, l);
        return eb;
    }

    /// Spawn a point light entity (`Transform` + `Light`).
    EntityBuilder!W spawnPointLight(string name = "point_light", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        auto eb = spawn(name, file, line);
        Light l;
        l.type = LightType.point;
        l.intensity = 8.0f;
        l.range = 12.0f;
        _world.set(eb.id, l);
        return eb;
    }

    /// Spawn a spot light entity (`Transform` + `Light`).
    EntityBuilder!W spawnSpotLight(string name = "spot_light", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        auto eb = spawn(name, file, line);
        Light l;
        l.type = LightType.spot;
        l.intensity = 12.0f;
        l.range = 16.0f;
        l.innerConeDeg = 15.0f;
        l.outerConeDeg = 25.0f;
        _world.set(eb.id, l);
        return eb;
    }
}

/// Fluent component configurator for a single spawned or existing entity.
struct EntityBuilder(W) {
    private W* _world;
    private EntityId _id = noEntity;
    private bool _recordOrigin = defaultRecordSourceOrigin;

    /// Underlying `EntityId`.
    EntityId id() const pure nothrow @nogc { return _id; }

    /// Alias for `id()` at the end of a builder chain.
    EntityId build() const pure nothrow @nogc { return _id; }

    // -----------------------------------------------------------------------
    // Hierarchy & generic component attachment
    // -----------------------------------------------------------------------

    /// Link this entity under `parentId` via `Parent`.
    EntityBuilder!W parent(EntityId parentId) return scope @trusted {
        _world.set(_id, Parent(parentId));
        return this;
    }

    /// Link this entity under `parentBuilder.id()` via `Parent`.
    EntityBuilder!W parent(EntityBuilder!W parentBuilder) return scope @trusted {
        return parent(parentBuilder.id);
    }

    /// Spawn a child entity parented to this entity.
    EntityBuilder!W child(string name = "", string file = __FILE__, uint line = __LINE__) return scope @trusted {
        auto b = WorldBuilder!W(_world, _recordOrigin);
        return b.spawn(name, file, line).parent(_id);
    }

    /// Attach or overwrite any custom POD component.
    EntityBuilder!W withComponent(C)(C comp) return scope @trusted {
        _world.set(_id, comp);
        return this;
    }

    // -----------------------------------------------------------------------
    // Transform
    // -----------------------------------------------------------------------

    /// Set local position.
    EntityBuilder!W at(float x, float y, float z) return scope @trusted {
        return at(Vec3(x, y, z));
    }

    /// Set local position.
    EntityBuilder!W at(Vec3 pos) return scope @trusted {
        auto t = getOrInit!Transform();
        t.position = pos;
        _world.set(_id, t);
        return this;
    }

    /// Set local rotation from intrinsic YXZ Euler angles in degrees `(pitchX, yawY, rollZ)`.
    EntityBuilder!W rotDeg(float pitchX, float yawY, float rollZ) return scope @trusted {
        return rotDeg(Vec3(pitchX, yawY, rollZ));
    }

    /// Set local rotation from intrinsic YXZ Euler angles in degrees.
    EntityBuilder!W rotDeg(Vec3 deg) return scope @trusted {
        auto t = getOrInit!Transform();
        t.rotation = Quat.fromEulerYXZ(deg);
        _world.set(_id, t);
        return this;
    }

    /// Set local rotation from quaternion.
    EntityBuilder!W rotQuat(Quat q) return scope @trusted {
        auto t = getOrInit!Transform();
        t.rotation = q.normalized();
        _world.set(_id, t);
        return this;
    }

    /// Set uniform local scale.
    EntityBuilder!W scale(float s) return scope @trusted {
        return scale(Vec3(s, s, s));
    }

    /// Set non-uniform local scale.
    EntityBuilder!W scale(float x, float y, float z) return scope @trusted {
        return scale(Vec3(x, y, z));
    }

    /// Set non-uniform local scale.
    EntityBuilder!W scale(Vec3 s) return scope @trusted {
        auto t = getOrInit!Transform();
        t.scale = s;
        _world.set(_id, t);
        return this;
    }

    /// Orient local `-Z` toward `target` (matching `sceneCameraToGpu` convention).
    EntityBuilder!W lookAt(float tx, float ty, float tz) return scope @trusted {
        return lookAt(Vec3(tx, ty, tz));
    }

    /// Orient local `-Z` toward `target` (matching `sceneCameraToGpu` convention).
    EntityBuilder!W lookAt(Vec3 target) return scope @trusted {
        auto t = getOrInit!Transform();
        immutable delta = target - t.position;
        if (delta.lengthSquared() <= 1e-10f)
            return this;
        immutable fwd = delta.normalized();
        immutable upRef = abs(fwd.y) > 0.999f ? Vec3(0, 0, -1) : Vec3(0, 1, 0);
        immutable right = fwd.cross(upRef).normalized();
        immutable up = right.cross(fwd);
        immutable zAxis = -fwd;

        Mat4 m;
        m.m[0] = right.x; m.m[1] = right.y; m.m[2] = right.z;
        m.m[4] = up.x;    m.m[5] = up.y;    m.m[6] = up.z;
        m.m[8] = zAxis.x; m.m[9] = zAxis.y; m.m[10] = zAxis.z;
        t.rotation = Quat.fromMat4(m);
        _world.set(_id, t);
        return this;
    }

    // -----------------------------------------------------------------------
    // Visuals
    // -----------------------------------------------------------------------

    /// Attach a unit cube visual without altering `Transform.scale`.
    EntityBuilder!W cube() return scope @trusted {
        Visual v;
        v.kind = VisualKind.cube;
        v.localHalfExtents = defaultHalfExtents(VisualKind.cube);
        _world.set(_id, v);
        return this;
    }

    /// Attach a cube visual and set `Transform.scale` to `(width, height, depth)`.
    EntityBuilder!W cube(float width, float height, float depth) return scope @trusted {
        cube();
        return scale(width, height, depth);
    }

    /// Attach a unit sphere visual without altering `Transform.scale`.
    EntityBuilder!W sphere() return scope @trusted {
        Visual v;
        v.kind = VisualKind.sphere;
        v.localHalfExtents = defaultHalfExtents(VisualKind.sphere);
        _world.set(_id, v);
        return this;
    }

    /// Attach a sphere visual of the given `radius` (unit sphere has radius 0.5, so scale = `2 * radius`).
    EntityBuilder!W sphere(float radius) return scope @trusted {
        sphere();
        immutable d = radius * 2.0f;
        return scale(d, d, d);
    }

    /// Attach a unit XZ plane visual without altering `Transform.scale`.
    EntityBuilder!W plane() return scope @trusted {
        Visual v;
        v.kind = VisualKind.plane;
        v.localHalfExtents = defaultHalfExtents(VisualKind.plane);
        _world.set(_id, v);
        return this;
    }

    /// Attach an XZ plane visual with `Transform.scale` `(width, 1, depth)`.
    EntityBuilder!W plane(float width, float depth) return scope @trusted {
        plane();
        return scale(width, 1.0f, depth);
    }

    /// Attach a `*.asset.json` glTF mesh visual.
    EntityBuilder!W mesh(string assetPath) return scope @trusted {
        Visual v;
        v.kind = VisualKind.mesh;
        v.localHalfExtents = defaultHalfExtents(VisualKind.mesh);
        v.assetPath = _world.strings.intern(assetPath);
        _world.set(_id, v);
        return this;
    }

    /// Attach a procedural chamfered box visual (`proc://beveled_box?...`).
    EntityBuilder!W beveledBox(Vec3 size, float bevel = 0.03f) return scope @trusted {
        return setProcShape(makeBeveledBoxSpec(size, bevel));
    }

    /// Attach a procedural chamfered box visual (`proc://beveled_box?...`).
    EntityBuilder!W beveledBox(float sx, float sy, float sz, float bevel = 0.03f) return scope @trusted {
        return setProcShape(makeBeveledBoxSpec(Vec3(sx, sy, sz), bevel));
    }

    /// Attach a procedural wedge ramp visual (`proc://ramp?...`).
    EntityBuilder!W ramp(float width, float height, float length) return scope @trusted {
        return setProcShape(makeRampSpec(width, height, length));
    }

    /// Attach a procedural flight of stairs visual (`proc://stairs?...`).
    EntityBuilder!W stairs(float width, float height, float depth, uint steps) return scope @trusted {
        return setProcShape(makeStairsSpec(width, height, depth, steps));
    }

    /// Attach a procedural architectural pillar visual (`proc://pillar?...`).
    EntityBuilder!W pillar(float radius, float height, uint segments = 16, float capHeight = 0.15f) return scope @trusted {
        return setProcShape(makePillarSpec(radius, height, segments, capHeight));
    }

    /// Attach a procedural semicircular archway visual (`proc://arch?...`).
    EntityBuilder!W arch(float span, float height, float depth, float thickness, uint segments = 12) return scope @trusted {
        return setProcShape(makeArchSpec(span, height, depth, thickness, segments));
    }

    /// Attach a procedural hollow room with doorway visual (`proc://hollow_room?...`).
    EntityBuilder!W hollowRoom(Vec3 innerSize, float wallThickness, float doorWidth = 1.4f, float doorHeight = 2.4f) return scope @trusted {
        return setProcShape(makeHollowRoomSpec(innerSize, wallThickness, doorWidth, doorHeight));
    }

    private EntityBuilder!W setProcShape(in ArchShapeSpec spec) return scope @trusted {
        Visual v;
        v.kind = VisualKind.mesh;
        v.localHalfExtents = archShapeSpecHalfExtents(spec);
        v.assetPath = _world.strings.intern(formatArchShapeUri(spec));
        _world.set(_id, v);
        return this;
    }

    // -----------------------------------------------------------------------
    // Materials
    // -----------------------------------------------------------------------

    /// Attach an OpenPBR `MaterialOverride` with solid base color, roughness, metalness, and opacity.
    EntityBuilder!W materialColor(
        float r, float g, float b,
        float roughness = 0.5f,
        float metallic = 0.0f,
        float opacity = 1.0f
    ) return scope @trusted {
        MaterialOverride m;
        m.baseColor = [r, g, b];
        m.specularRoughness = roughness;
        m.baseMetalness = metallic;
        m.geometryOpacity = opacity;
        m.active = 1;
        _world.set(_id, m);
        return this;
    }

    /// Attach a full `MaterialOverride` struct.
    EntityBuilder!W material(MaterialOverride mat) return scope @trusted {
        _world.set(_id, mat);
        return this;
    }

    /// Set emission color and luminance on `MaterialOverride`.
    EntityBuilder!W emissive(float r, float g, float b, float luminance = 1.0f) return scope @trusted {
        auto m = getOrInit!MaterialOverride();
        m.emissionColor = [r, g, b];
        m.emissionLuminance = luminance;
        m.active = 1;
        _world.set(_id, m);
        return this;
    }

    /// Apply a named OpenPBR material preset (`engine.graphics.material_presets`).
    EntityBuilder!W materialPreset(string presetName) return scope @trusted {
        MaterialParams p;
        if (materialPresetByName(presetName, p)) {
            _world.set(_id, materialOverrideFromParams(p));
            return this;
        }
        warn("WorldBuilder: unknown material preset '", presetName, "'; using neutral grey");
        MaterialOverride m;
        m.baseColor = [0.65f, 0.65f, 0.65f];
        m.specularRoughness = 0.5f;
        m.active = 1;
        _world.set(_id, m);
        return this;
    }

    // -----------------------------------------------------------------------
    // Physics
    // -----------------------------------------------------------------------

    /// Attach a static primitive box collider.
    EntityBuilder!W staticBox(
        Vec3 halfExtents = Vec3(0, 0, 0),
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        return setPrimitivePhysics(PhysicsMotion.static_, 1.0f, halfExtents, friction, restitution);
    }

    /// Attach a dynamic primitive box collider.
    EntityBuilder!W dynamicBox(
        float mass = 1.0f,
        Vec3 halfExtents = Vec3(0, 0, 0),
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        return setPrimitivePhysics(PhysicsMotion.dynamic_, mass, halfExtents, friction, restitution);
    }

    /// Attach a kinematic primitive box collider.
    EntityBuilder!W kinematicBox(
        Vec3 halfExtents = Vec3(0, 0, 0),
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        return setPrimitivePhysics(PhysicsMotion.kinematic, 1.0f, halfExtents, friction, restitution);
    }

    /// Attach a static primitive sphere collider (pair with `.sphere(...)`).
    EntityBuilder!W staticSphere(
        float radius = 0.0f,
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        immutable he = radius > 0.0f ? Vec3(radius, radius, radius) : Vec3(0, 0, 0);
        return setPrimitivePhysics(PhysicsMotion.static_, 1.0f, he, friction, restitution);
    }

    /// Attach a dynamic primitive sphere collider (pair with `.sphere(...)`).
    EntityBuilder!W dynamicSphere(
        float mass = 1.0f,
        float radius = 0.0f,
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        immutable he = radius > 0.0f ? Vec3(radius, radius, radius) : Vec3(0, 0, 0);
        return setPrimitivePhysics(PhysicsMotion.dynamic_, mass, he, friction, restitution);
    }

    /// Attach a kinematic primitive sphere collider (pair with `.sphere(...)`).
    EntityBuilder!W kinematicSphere(
        float radius = 0.0f,
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        immutable he = radius > 0.0f ? Vec3(radius, radius, radius) : Vec3(0, 0, 0);
        return setPrimitivePhysics(PhysicsMotion.kinematic, 1.0f, he, friction, restitution);
    }

    /// Attach a static triangle-mesh collider using the entity's `Visual.assetPath`.
    EntityBuilder!W staticMesh(float friction = 0.5f, float restitution = 0.0f) return scope @trusted {
        PhysicsBody pb;
        pb.enabled = 1;
        pb.motion = PhysicsMotion.static_;
        pb.shape = PhysicsShapeKind.triangleMesh;
        pb.friction = friction;
        pb.restitution = restitution;
        if (_world.has!Visual(_id)) {
            immutable v = _world.get!Visual(_id);
            pb.halfExtents = v.localHalfExtents;
            pb.assetPath = v.assetPath;
        }
        _world.set(_id, pb);
        return this;
    }

    /// Attach a convex-hull collider using the entity's `Visual.assetPath`.
    EntityBuilder!W convexHull(
        PhysicsMotion motion = PhysicsMotion.dynamic_,
        float mass = 1.0f,
        float friction = 0.5f,
        float restitution = 0.0f
    ) return scope @trusted {
        PhysicsBody pb;
        pb.enabled = 1;
        pb.motion = motion;
        pb.shape = PhysicsShapeKind.convexHull;
        pb.mass = mass;
        pb.friction = friction;
        pb.restitution = restitution;
        if (_world.has!Visual(_id)) {
            immutable v = _world.get!Visual(_id);
            pb.halfExtents = v.localHalfExtents;
            pb.assetPath = v.assetPath;
        }
        _world.set(_id, pb);
        return this;
    }

    // -----------------------------------------------------------------------
    // Camera
    // -----------------------------------------------------------------------

    /// Set vertical field of view in degrees on `Camera3D`.
    EntityBuilder!W fovDeg(float fov) return scope @trusted {
        auto cam = getOrInit!Camera3D();
        cam.fovYDeg = fov;
        _world.set(_id, cam);
        return this;
    }

    /// Set near and far clip planes on `Camera3D`.
    EntityBuilder!W clip(float nearPlane, float farPlane) return scope @trusted {
        auto cam = getOrInit!Camera3D();
        cam.nearPlane = nearPlane;
        cam.farPlane = farPlane;
        _world.set(_id, cam);
        return this;
    }

    /// Mark this camera as the active gameplay camera (clears `current` on other cameras when `true`).
    EntityBuilder!W current(bool isCurrent = true) return scope @trusted {
        if (isCurrent) {
            foreach (e; _world.query!Camera3D()) {
                if (!_world.alive(e) || e == _id) continue;
                auto other = _world.get!Camera3D(e);
                if (other.current != 0) {
                    other.current = 0;
                    _world.set(e, other);
                }
            }
        }
        auto cam = getOrInit!Camera3D();
        cam.current = isCurrent ? 1 : 0;
        _world.set(_id, cam);
        return this;
    }

    // -----------------------------------------------------------------------
    // Lights
    // -----------------------------------------------------------------------

    /// Orient light direction. For directional lights this is the surface→light `L` vector
    /// (matching `defaultSunLight`, e.g. `(0.4, 1.0, 0.3)`); for spot lights it is the beam ray.
    EntityBuilder!W direction(float dx, float dy, float dz) return scope @trusted {
        return direction(Vec3(dx, dy, dz));
    }

    /// Orient light direction (`L` vector for directional, beam ray for spot).
    EntityBuilder!W direction(Vec3 dir) return scope @trusted {
        if (dir.lengthSquared() <= 1e-10f)
            return this;
        immutable target = dir.normalized();
        immutable isDirectional = _world.has!Light(_id)
            && _world.get!Light(_id).type == LightType.directional;
        immutable localAxis = isDirectional ? Vec3(0, 1, 0) : Vec3(0, -1, 0);
        auto t = getOrInit!Transform();
        t.rotation = quatFromTo(localAxis, target);
        _world.set(_id, t);
        return this;
    }

    /// Set `Light.color`.
    EntityBuilder!W color(float r, float g, float b) return scope @trusted {
        auto l = getOrInit!Light();
        l.color = [r, g, b];
        _world.set(_id, l);
        return this;
    }

    /// Set `Light.intensity`.
    EntityBuilder!W intensity(float v) return scope @trusted {
        auto l = getOrInit!Light();
        l.intensity = v;
        _world.set(_id, l);
        return this;
    }

    /// Set `Light.range` (point/spot attenuation cutoff, or directional shadow ortho radius).
    EntityBuilder!W range(float r) return scope @trusted {
        auto l = getOrInit!Light();
        l.range = r;
        _world.set(_id, l);
        return this;
    }

    /// Set spot light inner/outer cone half-angles in degrees.
    EntityBuilder!W cones(float innerDeg, float outerDeg) return scope @trusted {
        auto l = getOrInit!Light();
        l.innerConeDeg = innerDeg;
        l.outerConeDeg = outerDeg < innerDeg ? innerDeg : outerDeg;
        _world.set(_id, l);
        return this;
    }

    /// Enable or disable shadow casting on `Light`.
    EntityBuilder!W shadows(bool enabled = true) return scope @trusted {
        auto l = getOrInit!Light();
        l.castShadows = enabled ? 1 : 0;
        _world.set(_id, l);
        return this;
    }

    // -----------------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------------

    private C getOrInit(C)() @trusted {
        if (_world.has!C(_id))
            return _world.get!C(_id);
        return C.init;
    }

    private EntityBuilder!W setPrimitivePhysics(
        PhysicsMotion motion,
        float mass,
        Vec3 halfExtents,
        float friction,
        float restitution
    ) return scope @trusted {
        PhysicsBody pb;
        pb.enabled = 1;
        pb.motion = motion;
        pb.shape = PhysicsShapeKind.primitive;
        pb.mass = mass;
        pb.friction = friction;
        pb.restitution = restitution;
        if (halfExtents.x > 0 || halfExtents.y > 0 || halfExtents.z > 0) {
            pb.halfExtents = halfExtents;
        } else if (_world.has!Visual(_id)) {
            pb.halfExtents = _world.get!Visual(_id).localHalfExtents;
        }
        _world.set(_id, pb);
        return this;
    }
}

private Quat quatFromTo(Vec3 from, Vec3 to) pure nothrow @nogc {
    immutable f = from.normalized();
    immutable t = to.normalized();
    immutable d = f.dot(t);
    if (d > 0.99999f)
        return Quat.identity();
    if (d < -0.99999f) {
        immutable ortho = abs(f.x) < 0.9f ? Vec3(1, 0, 0) : Vec3(0, 0, 1);
        immutable axis = f.cross(ortho).normalized();
        return Quat(axis.x, axis.y, axis.z, 0.0f);
    }
    immutable c = f.cross(t);
    return Quat(c.x, c.y, c.z, 1.0f + d).normalized();
}

@("builder: spawned components, hierarchy, Euler-to-Quat, camera, and lights")
@safe unittest {
    import engine.ecs.scene_world : SceneWorld;
    import engine.runtime.components : worldPosition;
    import engine.runtime.lighting : SceneLightSettings, packLightsFromWorld;
    import engine.runtime.scene_renderer : findCurrentCamera, sceneCameraToGpu;

    SceneWorld world;
    auto b = worldBuilder(world);

    immutable floor = b.spawn("floor")
        .at(0, -0.5f, 0)
        .cube(10, 0.5f, 10)
        .materialColor(0.35f, 0.37f, 0.40f, 0.85f)
        .staticBox()
        .id();

    assert(world.has!Name(floor));
    assert(world.strings.get(world.get!Name(floor).id) == "floor");
    assert(world.get!Transform(floor).position == Vec3(0, -0.5f, 0));
    assert(world.get!Transform(floor).scale == Vec3(10, 0.5f, 10));
    assert(world.get!Visual(floor).kind == VisualKind.cube);
    assert(world.get!MaterialOverride(floor).specularRoughness == 0.85f);
    assert(world.get!PhysicsBody(floor).motion == PhysicsMotion.static_);
    assert(world.get!PhysicsBody(floor).enabled == 1);

    debug {
        assert(world.has!SourceOrigin(floor));
        assert(world.get!SourceOrigin(floor).line > 0);
    }

    // Euler -> Quat round-trip & dynamic sphere
    immutable hero = b.spawn("hero")
        .at(0, 2.0f, 0)
        .rotDeg(15.0f, 45.0f, -10.0f)
        .sphere(0.5f)
        .materialPreset("brushed_steel")
        .dynamicSphere(1.5f)
        .id();

    immutable euler = world.get!Transform(hero).rotation.toEulerYXZ();
    assert(abs(euler.x - 15.0f) < 0.01f);
    assert(abs(euler.y - 45.0f) < 0.01f);
    assert(abs(euler.z + 10.0f) < 0.01f);
    assert(world.get!Visual(hero).kind == VisualKind.sphere);
    assert(world.get!PhysicsBody(hero).motion == PhysicsMotion.dynamic_);
    assert(world.get!PhysicsBody(hero).mass == 1.5f);

    // Parent-child hierarchy
    immutable childId = b.edit(hero).child("weapon").at(1, 0, 0).id();
    assert(world.has!Parent(childId));
    assert(world.get!Parent(childId).entity == hero);
    immutable wp = worldPosition(world, childId);
    assert(abs(wp.y - 2.0f) < 0.5f);

    // Camera lookAt + current exclusivity
    immutable oldCam = b.spawnCamera("old_cam").current(true).id();
    immutable cam = b.spawnCamera("main_cam")
        .at(0, 4, 9)
        .lookAt(0, 0.5f, 0)
        .fovDeg(55)
        .current()
        .id();

    assert(world.get!Camera3D(oldCam).current == 0);
    assert(world.get!Camera3D(cam).current == 1);
    assert(world.get!Camera3D(cam).fovYDeg == 55);
    assert(findCurrentCamera(world) == cam);

    immutable gpuCam = sceneCameraToGpu(world, cam, 1280, 720);
    immutable expectedDir = (Vec3(0, 0.5f, 0) - Vec3(0, 4, 9)).normalized();
    immutable actualDir = (gpuCam.target - gpuCam.position).normalized();
    assert(abs(actualDir.x - expectedDir.x) < 1e-4f);
    assert(abs(actualDir.y - expectedDir.y) < 1e-4f);
    assert(abs(actualDir.z - expectedDir.z) < 1e-4f);

    // Directional light direction(L) + shadows
    immutable sun = b.spawnDirLight("sun")
        .direction(0.4f, 1.0f, 0.3f)
        .intensity(2.5f)
        .shadows(true)
        .id();
    assert(world.get!Light(sun).castShadows == 1);

    SceneLightSettings ls;
    immutable packed = packLightsFromWorld(world, ls);
    assert(packed.dirEnabled);
    immutable expSun = Vec3(0.4f, 1.0f, 0.3f).normalized();
    assert(abs(packed.dir.direction.x - expSun.x) < 1e-4f);
    assert(abs(packed.dir.direction.y - expSun.y) < 1e-4f);
    assert(abs(packed.dir.direction.z - expSun.z) < 1e-4f);
}
