/// Textual World Oracle (`engine.devtools.world_oracle`) — compact, deterministic
/// spatial, visibility, physics, asset, and GC diagnostics for headless verification.
module engine.devtools.world_oracle;

import std.algorithm : max, min, sort;
import std.array : appender, Appender;
import std.file : exists;
import std.format : formattedWrite; // lint:allow(no-format-in-hotpath): headless oracle diagnostic report formatting
import std.math : abs, isFinite, PI, tan;
import std.path : baseName;

import engine.assets.asset_file : AssetKind, loadAssetFile;
import engine.core.pod : isPod;
import engine.core.strings : StringId;
import engine.ecs.store : EntityId, noEntity;
import engine.graphics.arch_shape_spec :
    ArchShapeKind, ArchShapeSpec, isProcShapeUri, parseArchShapeUri,
    pointInHollowRoomInterior;
import engine.math.mat : Mat4;
import engine.math.quat : Quat;
import engine.math.vec : Vec3, Vec4;
import engine.runtime.components :
    Camera3D, Name, PhysicsBody, PhysicsMotion, SourceOrigin, Visual, VisualKind,
    defaultHalfExtents, worldMatrix, worldPosition;
import engine.runtime.lighting : countLightBudgets;
import engine.runtime.scene_renderer : SceneRenderer, findCurrentCamera, sceneCameraToGpu;
import engine.scene.camera : Camera;
import engine.scene.graph : Transform;
import engine.scene.light : Light, LightType;

@safe:

/// POD fixed-capacity UTF-8 text buffer for lint-clean engine diagnostic structs.
struct FixedText(size_t N) {
    char[N] buf = 0;
    uint len = 0;

    void set(scope const(char)[] s) pure nothrow @nogc {
        immutable n = s.length < N ? s.length : N;
        if (n > 0)
            buf[0 .. n] = s[0 .. n];
        len = cast(uint) n;
    }

    const(char)[] slice() const return pure nothrow @nogc {
        return buf[0 .. len];
    }

    bool empty() const pure nothrow @nogc {
        return len == 0;
    }
}

static assert(isPod!(FixedText!64));

/// Frustum visibility classification for an entity's world AABB.
enum VisibilityStatus : ubyte {
    visible = 0,
    offBehind = 1,
    offLeft = 2,
    offRight = 3,
    offAbove = 4,
    offBelow = 5,
    offNear = 6,
    offFar = 7,
}

/// Built-in World Oracle anomaly codes.
enum OracleWarningCode : ubyte {
    nanTransform = 0,
    zeroScale = 1,
    fellOutOfWorld = 2,
    missingAsset = 3,
    noCamera = 4,
    noLights = 5,
    cameraClipping = 6,
    allEntitiesOffscreen = 7,
    gcAllocation = 8,
}

/// Supported camera angles for multi-view contact sheets.
enum ShotView : ubyte {
    main = 0,
    top = 1,
    side = 2,
    iso = 3,
}

/// Configuration for `inspectWorld`.
struct OracleOptions {
    float fallOutY = -50.0f;
    bool assertNoGc = false;
    uint maxEntities = 64;
    uint viewportW = 1280;
    uint viewportH = 720;
    uint frame = 0;
    double timeSec = 0.0;
    float dt = 1.0f / 60.0f;
    ulong seed = 0;
    uint draws = 0;
    ulong gcBytes = 0;
    double frameMs = 0.0;
    bool hasLightingPreset = false;
}

/// Summary metrics for an inspected frame.
struct OracleMetrics {
    uint frame = 0;
    double timeSec = 0.0;
    float dt = 1.0f / 60.0f;
    ulong seed = 0;
    uint totalEntities = 0;
    uint renderableEntities = 0;
    uint visibleEntities = 0;
    uint draws = 0;
    uint dirLights = 0;
    uint pointLights = 0;
    uint spotLights = 0;
    ulong gcBytes = 0;
    double frameMs = 0.0;
    bool hasLightingPreset = false;
}

/// Active camera summary in `WorldReport`.
struct CameraReport {
    FixedText!64 nameBuf;
    bool hasSceneCamera = false;
    Vec3 position = Vec3(0.0f, 4.0f, 9.0f);
    Vec3 lookAt = Vec3(0.0f, 0.5f, 0.0f);
    float fovYDeg = 51.57f;
    float aspect = 16.0f / 9.0f;

    const(char)[] name() const return pure nothrow @nogc { return nameBuf.slice(); }
}

/// Per-entity spatial and visibility projection record.
struct EntityReport {
    EntityId id = noEntity;
    FixedText!64 nameBuf;
    FixedText!128 sourceFileBuf;
    uint sourceLine = 0;
    Vec3 position;
    Vec3 aabbMin;
    Vec3 aabbMax;
    Vec3 aabbSize;
    VisibilityStatus visibility = VisibilityStatus.visible;
    float screenU0 = 0.0f;
    float screenU1 = 0.0f;
    float screenV0 = 0.0f;
    float screenV1 = 0.0f;
    float coveragePct = 0.0f;
    float distance = 0.0f;

    const(char)[] name() const return pure nothrow @nogc { return nameBuf.slice(); }
    const(char)[] sourceFile() const return pure nothrow @nogc { return sourceFileBuf.slice(); }
}

/// Single anomaly warning emitted by the oracle.
struct OracleWarning {
    OracleWarningCode code;
    FixedText!64 entityNameBuf;
    FixedText!128 sourceFileBuf;
    uint sourceLine = 0;
    FixedText!256 messageBuf;

    const(char)[] entityName() const return pure nothrow @nogc { return entityNameBuf.slice(); }
    const(char)[] sourceFile() const return pure nothrow @nogc { return sourceFileBuf.slice(); }
    const(char)[] message() const return pure nothrow @nogc { return messageBuf.slice(); }
}

/// Complete inspection snapshot returned by `inspectWorld`.
struct WorldReport {
    OracleMetrics metrics;
    CameraReport camera;
    EntityReport[] entities;
    uint omittedEntities = 0;
    OracleWarning[] warnings;
    Vec3 sceneBoundsMin;
    Vec3 sceneBoundsMax;
    bool hasSceneBounds = false;
}

/// Human-readable canonical code string for `OracleWarningCode`.
string warningCodeName(OracleWarningCode code) pure nothrow @nogc {
    final switch (code) {
        case OracleWarningCode.nanTransform:         return "NAN_TRANSFORM";
        case OracleWarningCode.zeroScale:            return "ZERO_SCALE";
        case OracleWarningCode.fellOutOfWorld:       return "FELL_OUT_OF_WORLD";
        case OracleWarningCode.missingAsset:         return "MISSING_ASSET";
        case OracleWarningCode.noCamera:             return "NO_CAMERA";
        case OracleWarningCode.noLights:             return "NO_LIGHTS";
        case OracleWarningCode.cameraClipping:       return "CAMERA_CLIPPING";
        case OracleWarningCode.allEntitiesOffscreen: return "ALL_ENTITIES_OFFSCREEN";
        case OracleWarningCode.gcAllocation:         return "GC_ALLOCATION";
    }
}

/// Compact label for `VisibilityStatus`.
string visibilityLabel(VisibilityStatus v) pure nothrow @nogc {
    final switch (v) {
        case VisibilityStatus.visible:   return "VIS";
        case VisibilityStatus.offBehind: return "OFF(behind)";
        case VisibilityStatus.offLeft:   return "OFF(left)";
        case VisibilityStatus.offRight:  return "OFF(right)";
        case VisibilityStatus.offAbove:  return "OFF(above)";
        case VisibilityStatus.offBelow:  return "OFF(below)";
        case VisibilityStatus.offNear:   return "OFF(near)";
        case VisibilityStatus.offFar:    return "OFF(far)";
    }
}

/// Parse a shot view token (`main`, `top`, `side`, `iso`).
bool parseShotView(scope const(char)[] raw, out ShotView view) pure nothrow @nogc {
    if (raw == "main") { view = ShotView.main; return true; }
    if (raw == "top")  { view = ShotView.top;  return true; }
    if (raw == "side") { view = ShotView.side; return true; }
    if (raw == "iso")  { view = ShotView.iso;  return true; }
    return false;
}

/// Canonical label for `ShotView`.
string shotViewName(ShotView view) pure nothrow @nogc {
    final switch (view) {
        case ShotView.main: return "main";
        case ShotView.top:  return "top";
        case ShotView.side: return "side";
        case ShotView.iso:  return "iso";
    }
}

/// Build an auto-framed camera for `view` using `sceneBounds` when available.
Camera buildShotCamera(
    ShotView view,
    ref const Camera mainCam,
    Vec3 boundsMin,
    Vec3 boundsMax,
    bool hasBounds,
    float aspect
) pure nothrow @nogc {
    immutable float safeAspect = aspect > 0.01f ? aspect : (16.0f / 9.0f);
    if (view == ShotView.main) {
        Camera c = mainCam;
        c.aspect = safeAspect;
        return c;
    }

    if (!hasBounds) {
        boundsMin = Vec3(-3.0f, 0.0f, -3.0f);
        boundsMax = Vec3(3.0f, 3.0f, 3.0f);
    }

    immutable Vec3 center = (boundsMin + boundsMax) * 0.5f;
    immutable Vec3 halfExt = (boundsMax - boundsMin) * 0.5f;
    float radius = halfExt.length();
    if (!isFinite(radius) || radius < 1.5f)
        radius = 1.5f;

    immutable float fovY = (mainCam.fovY > 0.1f && mainCam.fovY < 3.0f) ? mainCam.fovY : 0.9f;
    immutable float halfTan = tan(fovY * 0.5f);
    float dist = (radius / (halfTan > 0.05f ? halfTan : 0.45f)) * 1.25f;
    if (!isFinite(dist) || dist < 3.0f)
        dist = 3.0f;

    immutable float nearP = mainCam.near > 0.001f ? mainCam.near : 0.1f;
    float farP = dist + radius * 4.0f;
    if (farP < mainCam.far)
        farP = mainCam.far;
    if (farP < nearP + 10.0f)
        farP = nearP + 10.0f;

    Camera c = Camera.create(fovY, safeAspect, nearP, farP);
    final switch (view) {
        case ShotView.main:
            break;
        case ShotView.top:
            c.up = Vec3(0.0f, 0.0f, -1.0f);
            c.lookAt(center + Vec3(0.0f, dist, 0.0f), center);
            break;
        case ShotView.side:
            c.up = Vec3(0.0f, 1.0f, 0.0f);
            c.lookAt(center + Vec3(dist, radius * 0.25f, 0.0f), center);
            break;
        case ShotView.iso:
            immutable Vec3 isoDir = Vec3(1.0f, 0.85f, 1.0f).normalized();
            c.up = Vec3(0.0f, 1.0f, 0.0f);
            c.lookAt(center + isoDir * dist, center);
            break;
    }
    return c;
}

/// Inspect `world` at the current simulation state and return a `WorldReport`.
WorldReport inspectWorld(W)(
    ref W world,
    OracleOptions opts = OracleOptions.init,
    const(SceneRenderer)* renderer = null
) {
    WorldReport report;
    report.metrics.frame = opts.frame;
    report.metrics.timeSec = opts.timeSec;
    report.metrics.dt = opts.dt;
    report.metrics.seed = opts.seed;
    report.metrics.draws = opts.draws;
    report.metrics.gcBytes = opts.gcBytes;
    report.metrics.frameMs = opts.frameMs;

    immutable uint vpW = opts.viewportW > 0 ? opts.viewportW : 1280;
    immutable uint vpH = opts.viewportH > 0 ? opts.viewportH : 720;
    immutable float aspect = cast(float) vpW / cast(float) vpH;

    // Resolve active camera (or deterministic fallback matching GameApp).
    immutable EntityId camEntity = findCurrentCamera(world);
    Camera viewCam;
    if (camEntity != noEntity) {
        viewCam = sceneCameraToGpu(world, camEntity, cast(float) vpW, cast(float) vpH);
        report.camera.hasSceneCamera = true;
        report.camera.nameBuf.set(entityDisplayName(world, camEntity, "camera"));
    } else {
        viewCam = Camera.create(0.9f, aspect, 0.1f, 1000.0f);
        viewCam.lookAt(Vec3(0.0f, 4.0f, 9.0f), Vec3(0.0f, 0.5f, 0.0f));
        report.camera.hasSceneCamera = false;
        report.camera.nameBuf.set("default_cam");
        report.warnings ~= makeWarning(
            OracleWarningCode.noCamera,
            "", "", 0,
            "scene has no active Camera3D (using default overview camera)",
        );
    }
    report.camera.position = viewCam.position;
    report.camera.lookAt = viewCam.target;
    report.camera.fovYDeg = viewCam.fovY * (180.0f / cast(float) PI);
    report.camera.aspect = viewCam.aspect;

    // Light budgets.
    uint dirLights = 0, pointLights = 0, spotLights = 0;
    foreach (e; world.query!Light()) {
        if (!world.alive(e)) continue;
        immutable l = world.get!Light(e);
        final switch (l.type) {
            case LightType.directional: dirLights++; break;
            case LightType.point:       pointLights++; break;
            case LightType.spot:        spotLights++; break;
        }
    }
    report.metrics.dirLights = dirLights;
    report.metrics.pointLights = pointLights;
    report.metrics.spotLights = spotLights;
    if (dirLights + pointLights + spotLights == 0 && !opts.hasLightingPreset) {
        report.warnings ~= makeWarning(
            OracleWarningCode.noLights,
            "", "", 0,
            "scene has no lights (renderer falls back to default sun)",
        );
    }

    // Collect all alive Transform entities in deterministic ID order.
    EntityId[] ids;
    foreach (e; world.query!Transform()) {
        if (world.alive(e))
            ids ~= e;
    }
    sort(ids);
    report.metrics.totalEntities = cast(uint) ids.length;

    immutable Mat4 vp = viewCam.viewProjection();
    Vec3 boundsMin = Vec3(float.infinity, float.infinity, float.infinity);
    Vec3 boundsMax = Vec3(-float.infinity, -float.infinity, -float.infinity);
    bool anyBounds = false;

    foreach (e; ids) {
        immutable string eName = entityDisplayName(world, e, "entity");
        string srcFile;
        uint srcLine = 0;
        readSourceOrigin(world, e, srcFile, srcLine);

        immutable Transform tr = world.get!Transform(e);
        immutable bool transformFinite = isTransformFinite(tr);
        if (!transformFinite) {
            report.warnings ~= makeWarning(
                OracleWarningCode.nanTransform,
                eName, srcFile, srcLine,
                formatTransformNanMsg(eName, srcFile, srcLine),
            );
        }

        Vec3 wPos = tr.position;
        if (transformFinite) {
            wPos = worldPosition(world, e);
            if (!isVecFinite(wPos)) {
                report.warnings ~= makeWarning(
                    OracleWarningCode.nanTransform,
                    eName, srcFile, srcLine,
                    formatTransformNanMsg(eName, srcFile, srcLine),
                );
            }
        }

        // Check FELL_OUT_OF_WORLD on dynamic PhysicsBody.
        if (world.has!PhysicsBody(e)) {
            immutable pb = world.get!PhysicsBody(e);
            if (pb.enabled != 0 && pb.motion == PhysicsMotion.dynamic_
                    && isFinite(wPos.y) && wPos.y < opts.fallOutY) {
                report.warnings ~= makeWarning(
                    OracleWarningCode.fellOutOfWorld,
                    eName, srcFile, srcLine,
                    formatLocPrefix(eName, srcFile, srcLine)
                        ~ formatFloatMsg("dynamic body y=", wPos.y, " < ", opts.fallOutY),
                );
            }
        }

        if (!world.has!Visual(e))
            continue;
        immutable Visual vis = world.get!Visual(e);
        if (vis.kind == VisualKind.none)
            continue;

        report.metrics.renderableEntities++;

        // ZERO_SCALE check on local Transform.
        immutable bool zeroLocal = abs(tr.scale.x) <= 1e-5f
            || abs(tr.scale.y) <= 1e-5f
            || abs(tr.scale.z) <= 1e-5f;
        if (zeroLocal) {
            report.warnings ~= makeWarning(
                OracleWarningCode.zeroScale,
                eName, srcFile, srcLine,
                formatLocPrefix(eName, srcFile, srcLine) ~ "visual has zero scale axis",
            );
        }

        // MISSING_ASSET check for VisualKind.mesh.
        if (vis.kind == VisualKind.mesh) {
            if (isMeshAssetMissing(world, vis, renderer)) {
                immutable string assetStr = vis.assetPath.isNull
                    ? "<empty>"
                    : world.strings.get(vis.assetPath).idup;
                report.warnings ~= makeWarning(
                    OracleWarningCode.missingAsset,
                    eName, srcFile, srcLine,
                    formatLocPrefix(eName, srcFile, srcLine)
                        ~ "mesh asset missing or failed to load: " ~ assetStr,
                );
            }
        }

        if (!transformFinite || !isVecFinite(wPos))
            continue;

        // World AABB from worldMatrix * localHalfExtents.
        Vec3 he = vis.localHalfExtents;
        if (!isVecFinite(he) || (he.x <= 0.0f && he.y <= 0.0f && he.z <= 0.0f))
            he = defaultHalfExtents(vis.kind);

        immutable Mat4 model = worldMatrix(world, e);
        Vec3 aabbMin;
        Vec3 aabbMax;
        computeWorldAabb(model, he, aabbMin, aabbMax);
        if (!isVecFinite(aabbMin) || !isVecFinite(aabbMax))
            continue;

        if (!zeroLocal) {
            boundsMin = minVec(boundsMin, aabbMin);
            boundsMax = maxVec(boundsMax, aabbMax);
            anyBounds = true;
        }

        // CAMERA_CLIPPING check (ignore camera's own entity and hollowRoom open interiors).
        if (e != camEntity && pointInsideAabb(viewCam.position, aabbMin, aabbMax)) {
            bool insideHollowInterior = false;
            if (vis.kind == VisualKind.mesh && !vis.assetPath.isNull) {
                const uri = world.strings.get(vis.assetPath);
                ArchShapeSpec spec;
                string procErr;
                if (parseArchShapeUri(uri, spec, procErr) && spec.kind == ArchShapeKind.hollowRoom) {
                    immutable delta = viewCam.position - wPos;
                    immutable unrot = tr.rotation.conjugate().rotate(delta);
                    immutable sx = abs(tr.scale.x) > 1e-5f ? tr.scale.x : 1.0f;
                    immutable sy = abs(tr.scale.y) > 1e-5f ? tr.scale.y : 1.0f;
                    immutable sz = abs(tr.scale.z) > 1e-5f ? tr.scale.z : 1.0f;
                    immutable localCam = Vec3(unrot.x / sx, unrot.y / sy, unrot.z / sz);
                    insideHollowInterior = pointInHollowRoomInterior(spec, localCam);
                }
            }
            if (!insideHollowInterior) {
                report.warnings ~= makeWarning(
                    OracleWarningCode.cameraClipping,
                    eName, srcFile, srcLine,
                    formatLocPrefix(eName, srcFile, srcLine) ~ "camera position lies inside entity AABB",
                );
            }
        }

        EntityReport er;
        er.id = e;
        er.nameBuf.set(eName);
        er.sourceFileBuf.set(srcFile);
        er.sourceLine = srcLine;
        er.position = wPos;
        er.aabbMin = aabbMin;
        er.aabbMax = aabbMax;
        er.aabbSize = aabbMax - aabbMin;
        er.distance = ((aabbMin + aabbMax) * 0.5f - viewCam.position).length();

        projectWorldAabb(vp, aabbMin, aabbMax, er);
        if (er.visibility == VisibilityStatus.visible)
            report.metrics.visibleEntities++;

        if (report.entities.length < opts.maxEntities)
            report.entities ~= er;
        else
            report.omittedEntities++;
    }

    report.hasSceneBounds = anyBounds;
    if (anyBounds) {
        report.sceneBoundsMin = boundsMin;
        report.sceneBoundsMax = boundsMax;
    }

    if (report.metrics.renderableEntities > 0 && report.metrics.visibleEntities == 0) {
        report.warnings ~= makeWarning(
            OracleWarningCode.allEntitiesOffscreen,
            "", "", 0,
            "zero renderable entities project inside viewport frustum",
        );
    }

    if (opts.assertNoGc && opts.gcBytes > 0) {
        auto app = appender!string();
        formattedWrite(app, "detected %s GC bytes allocated during measured frame loop", opts.gcBytes);
        report.warnings ~= makeWarning(
            OracleWarningCode.gcAllocation,
            "", "", 0,
            app.data,
        );
    }

    return report;
}

/// Format `WorldReport` as compact plain text (~200–400 tokens for standard scenes).
string formatOracleText(ref const WorldReport r) {
    auto buf = appender!string();

    formattedWrite(buf,
        "[frame=%s t=%.2fs dt=%.4fs seed=%s]\n",
        r.metrics.frame, r.metrics.timeSec, r.metrics.dt, r.metrics.seed);

    const camName = r.camera.name();
    formattedWrite(buf,
        "cam: %s pos=(%.2f, %.2f, %.2f) look=(%.2f, %.2f, %.2f) fov=%.0fdeg aspect=%.2f\n",
        camName.length > 0 ? camName : "default_cam",
        r.camera.position.x, r.camera.position.y, r.camera.position.z,
        r.camera.lookAt.x, r.camera.lookAt.y, r.camera.lookAt.z,
        r.camera.fovYDeg, r.camera.aspect);

    formattedWrite(buf,
        "metrics: entities=%s visible=%s draws=%s lights=%s(dir=%s,pt=%s,sp=%s) gc_bytes=%s frame_ms=%.2f\n",
        r.metrics.totalEntities,
        r.metrics.visibleEntities,
        r.metrics.draws,
        r.metrics.dirLights + r.metrics.pointLights + r.metrics.spotLights,
        r.metrics.dirLights, r.metrics.pointLights, r.metrics.spotLights,
        r.metrics.gcBytes,
        r.metrics.frameMs);

    buf.put("entities:\n");
    if (r.entities.length == 0) {
        buf.put("  (none)\n");
    } else {
        foreach (ref e; r.entities) {
            buf.put("  ");
            putPadded(buf, e.name(), 10);
            const srcFile = e.sourceFile();
            if (srcFile.length > 0 && e.sourceLine > 0) {
                formattedWrite(buf, " [%s:%s]", srcFile, e.sourceLine);
            }
            formattedWrite(buf,
                " pos=(%.2f, %.2f, %.2f) aabb=%.1fx%.1fx%.1f %s",
                e.position.x, e.position.y, e.position.z,
                e.aabbSize.x, e.aabbSize.y, e.aabbSize.z,
                visibilityLabel(e.visibility));
            if (e.visibility == VisibilityStatus.visible) {
                formattedWrite(buf,
                    " screen=[%.2f..%.2f, %.2f..%.2f] cov=%.1f%%",
                    e.screenU0, e.screenU1, e.screenV0, e.screenV1, e.coveragePct);
            }
            formattedWrite(buf, " dist=%.1fm\n", e.distance);
        }
        if (r.omittedEntities > 0) {
            formattedWrite(buf, "  ... (+%s more entities)\n", r.omittedEntities);
        }
    }

    if (r.warnings.length == 0) {
        buf.put("warnings: none\n");
    } else {
        buf.put("warnings:\n");
        foreach (ref w; r.warnings) {
            formattedWrite(buf, "  [%s] %s\n", warningCodeName(w.code), w.message());
        }
    }

    return buf.data;
}

/// Format `WorldReport` as a compact JSON object.
string formatOracleJson(ref const WorldReport r) {
    auto buf = appender!string();
    buf.put("{");
    formattedWrite(buf,
        `"frame":%s,"timeSec":%.4f,"dt":%.6f,"seed":%s,`,
        r.metrics.frame, r.metrics.timeSec, r.metrics.dt, r.metrics.seed);
    formattedWrite(buf,
        `"camera":{"name":"%s","hasSceneCamera":%s,"pos":[%.3f,%.3f,%.3f],"look":[%.3f,%.3f,%.3f],"fovDeg":%.2f,"aspect":%.4f},`,
        jsonEscape(r.camera.name()),
        r.camera.hasSceneCamera ? "true" : "false",
        r.camera.position.x, r.camera.position.y, r.camera.position.z,
        r.camera.lookAt.x, r.camera.lookAt.y, r.camera.lookAt.z,
        r.camera.fovYDeg, r.camera.aspect);
    formattedWrite(buf,
        `"metrics":{"entities":%s,"renderables":%s,"visible":%s,"draws":%s,"lights":{"dir":%s,"point":%s,"spot":%s},"gcBytes":%s,"frameMs":%.3f},`,
        r.metrics.totalEntities, r.metrics.renderableEntities, r.metrics.visibleEntities,
        r.metrics.draws,
        r.metrics.dirLights, r.metrics.pointLights, r.metrics.spotLights,
        r.metrics.gcBytes, r.metrics.frameMs);

    buf.put(`"entities":[`);
    foreach (i, ref e; r.entities) {
        if (i > 0) buf.put(",");
        formattedWrite(buf,
            `{"id":%s,"name":"%s","sourceFile":"%s","sourceLine":%s,"pos":[%.3f,%.3f,%.3f],"aabbSize":[%.3f,%.3f,%.3f],"visibility":"%s","screen":[%.3f,%.3f,%.3f,%.3f],"coveragePct":%.2f,"distance":%.2f}`,
            e.id, jsonEscape(e.name()), jsonEscape(e.sourceFile()), e.sourceLine,
            e.position.x, e.position.y, e.position.z,
            e.aabbSize.x, e.aabbSize.y, e.aabbSize.z,
            visibilityLabel(e.visibility),
            e.screenU0, e.screenU1, e.screenV0, e.screenV1,
            e.coveragePct, e.distance);
    }
    buf.put(`],"omittedEntities":`);
    formattedWrite(buf, "%s,", r.omittedEntities);

    buf.put(`"warnings":[`);
    foreach (i, ref w; r.warnings) {
        if (i > 0) buf.put(",");
        formattedWrite(buf,
            `{"code":"%s","entity":"%s","sourceFile":"%s","sourceLine":%s,"message":"%s"}`,
            warningCodeName(w.code), jsonEscape(w.entityName()),
            jsonEscape(w.sourceFile()), w.sourceLine, jsonEscape(w.message()));
    }
    buf.put(`]}`);
    return buf.data;
}

// ---------------------------------------------------------------------------
// Internal geometry, projection, and formatting helpers
// ---------------------------------------------------------------------------

private OracleWarning makeWarning(
    OracleWarningCode code,
    scope const(char)[] entityName,
    scope const(char)[] sourceFile,
    uint sourceLine,
    scope const(char)[] message
) pure nothrow @nogc {
    OracleWarning w;
    w.code = code;
    w.entityNameBuf.set(entityName);
    w.sourceFileBuf.set(sourceFile);
    w.sourceLine = sourceLine;
    w.messageBuf.set(message);
    return w;
}

private void putPadded(ref Appender!string buf, scope const(char)[] s, size_t width) pure {
    buf.put(s);
    if (s.length < width) {
        foreach (_; 0 .. width - s.length)
            buf.put(' ');
    }
}

private string entityDisplayName(W)(ref W world, EntityId id, string fallback) {
    static if (__traits(compiles, world.has!Name(id))) {
        if (world.has!Name(id)) {
            immutable n = world.get!Name(id);
            if (!n.id.isNull) {
                const s = world.strings.get(n.id);
                if (s.length > 0)
                    return s.idup;
            }
        }
    }
    auto buf = appender!string();
    formattedWrite(buf, "%s_%s", fallback, id);
    return buf.data;
}

private void readSourceOrigin(W)(ref W world, EntityId id, out string file, out uint line) {
    static if (__traits(compiles, world.has!SourceOrigin(id))) {
        if (world.has!SourceOrigin(id)) {
            immutable o = world.get!SourceOrigin(id);
            if (!o.file.isNull)
                file = baseName(world.strings.get(o.file).idup);
            line = o.line;
        }
    }
}

private string formatLocPrefix(string entityName, string srcFile, uint srcLine) {
    if (srcFile.length > 0 && srcLine > 0) {
        auto buf = appender!string();
        formattedWrite(buf, "%s (%s:%s): ", entityName, srcFile, srcLine);
        return buf.data;
    }
    return entityName.length > 0 ? (entityName ~ ": ") : "";
}

private string formatTransformNanMsg(string entityName, string srcFile, uint srcLine) {
    return formatLocPrefix(entityName, srcFile, srcLine) ~ "Transform contains NaN or Inf";
}

private string formatFloatMsg(string a, float v1, string b, float v2) {
    auto buf = appender!string();
    formattedWrite(buf, "%s%.2f%s%.2f", a, v1, b, v2);
    return buf.data;
}

private bool isVecFinite(Vec3 v) pure nothrow @nogc {
    return isFinite(v.x) && isFinite(v.y) && isFinite(v.z);
}

private bool isTransformFinite(ref const Transform tr) pure nothrow @nogc {
    return isVecFinite(tr.position)
        && isFinite(tr.rotation.x) && isFinite(tr.rotation.y)
        && isFinite(tr.rotation.z) && isFinite(tr.rotation.w)
        && isVecFinite(tr.scale);
}

private Vec3 minVec(Vec3 a, Vec3 b) pure nothrow @nogc {
    return Vec3(min(a.x, b.x), min(a.y, b.y), min(a.z, b.z));
}

private Vec3 maxVec(Vec3 a, Vec3 b) pure nothrow @nogc {
    return Vec3(max(a.x, b.x), max(a.y, b.y), max(a.z, b.z));
}

private bool pointInsideAabb(Vec3 p, Vec3 lo, Vec3 hi) pure nothrow @nogc {
    enum float eps = 1e-4f;
    if (hi.x - lo.x <= eps * 2 || hi.y - lo.y <= eps * 2 || hi.z - lo.z <= eps * 2) {
        return p.x >= lo.x && p.x <= hi.x
            && p.y >= lo.y && p.y <= hi.y
            && p.z >= lo.z && p.z <= hi.z;
    }
    return p.x > lo.x + eps && p.x < hi.x - eps
        && p.y > lo.y + eps && p.y < hi.y - eps
        && p.z > lo.z + eps && p.z < hi.z - eps;
}

private void computeWorldAabb(ref const Mat4 model, Vec3 he, out Vec3 outMin, out Vec3 outMax) pure nothrow @nogc {
    outMin = Vec3(float.infinity, float.infinity, float.infinity);
    outMax = Vec3(-float.infinity, -float.infinity, -float.infinity);

    foreach (i; 0 .. 8) {
        immutable float lx = (i & 1) ? he.x : -he.x;
        immutable float ly = (i & 2) ? he.y : -he.y;
        immutable float lz = (i & 4) ? he.z : -he.z;
        immutable Vec4 wc = model * Vec4(lx, ly, lz, 1.0f);
        immutable Vec3 p = Vec3(wc.x, wc.y, wc.z);
        outMin = minVec(outMin, p);
        outMax = maxVec(outMax, p);
    }
}

private void projectWorldAabb(
    ref const Mat4 vp,
    Vec3 aabbMin,
    Vec3 aabbMax,
    ref EntityReport er
) pure nothrow @nogc {
    Vec4[8] clip;
    bool[8] front;
    uint frontCount = 0;
    enum float wEps = 1e-4f;

    foreach (i; 0 .. 8) {
        immutable float wx = (i & 1) ? aabbMax.x : aabbMin.x;
        immutable float wy = (i & 2) ? aabbMax.y : aabbMin.y;
        immutable float wz = (i & 4) ? aabbMax.z : aabbMin.z;
        clip[i] = vp * Vec4(wx, wy, wz, 1.0f);
        front[i] = clip[i].w > wEps;
        if (front[i])
            frontCount++;
    }

    if (frontCount == 0) {
        er.visibility = VisibilityStatus.offBehind;
        er.coveragePct = 0.0f;
        return;
    }

    // Up to 8 corners + 12 clipped edges = 20 clip points max.
    Vec4[20] pts;
    uint ptCount = 0;
    foreach (i; 0 .. 8) {
        if (front[i])
            pts[ptCount++] = clip[i];
    }

    static immutable ubyte[2][12] edges = [
        [0, 1], [2, 3], [4, 5], [6, 7],
        [0, 2], [1, 3], [4, 6], [5, 7],
        [0, 4], [1, 5], [2, 6], [3, 7],
    ];
    foreach (edge; edges) {
        immutable ubyte a = edge[0];
        immutable ubyte b = edge[1];
        if (front[a] != front[b]) {
            immutable float dw = clip[b].w - clip[a].w;
            if (abs(dw) > 1e-8f) {
                immutable float t = (wEps - clip[a].w) / dw;
                pts[ptCount++] = Vec4(
                    clip[a].x + (clip[b].x - clip[a].x) * t,
                    clip[a].y + (clip[b].y - clip[a].y) * t,
                    clip[a].z + (clip[b].z - clip[a].z) * t,
                    wEps,
                );
            }
        }
    }

    float minX = float.infinity, maxX = -float.infinity;
    float minY = float.infinity, maxY = -float.infinity;
    float minZ = float.infinity, maxZ = -float.infinity;
    foreach (i; 0 .. ptCount) {
        immutable float invW = 1.0f / pts[i].w;
        immutable float nx = pts[i].x * invW;
        immutable float ny = pts[i].y * invW;
        immutable float nz = pts[i].z * invW;
        if (nx < minX) minX = nx;
        if (nx > maxX) maxX = nx;
        if (ny < minY) minY = ny;
        if (ny > maxY) maxY = ny;
        if (nz < minZ) minZ = nz;
        if (nz > maxZ) maxZ = nz;
    }

    immutable float u0 = (minX + 1.0f) * 0.5f;
    immutable float u1 = (maxX + 1.0f) * 0.5f;
    immutable float v0 = (1.0f - maxY) * 0.5f;
    immutable float v1 = (1.0f - minY) * 0.5f;

    er.screenU0 = u0;
    er.screenU1 = u1;
    er.screenV0 = v0;
    er.screenV1 = v1;

    if (maxX < -1.0f) {
        er.visibility = VisibilityStatus.offLeft;
        er.coveragePct = 0.0f;
        return;
    }
    if (minX > 1.0f) {
        er.visibility = VisibilityStatus.offRight;
        er.coveragePct = 0.0f;
        return;
    }
    if (maxY < -1.0f) {
        er.visibility = VisibilityStatus.offBelow;
        er.coveragePct = 0.0f;
        return;
    }
    if (minY > 1.0f) {
        er.visibility = VisibilityStatus.offAbove;
        er.coveragePct = 0.0f;
        return;
    }
    if (maxZ < 0.0f) {
        er.visibility = VisibilityStatus.offNear;
        er.coveragePct = 0.0f;
        return;
    }
    if (minZ > 1.0f) {
        er.visibility = VisibilityStatus.offFar;
        er.coveragePct = 0.0f;
        return;
    }

    er.visibility = VisibilityStatus.visible;
    immutable float cu0 = max(0.0f, min(1.0f, u0));
    immutable float cu1 = max(0.0f, min(1.0f, u1));
    immutable float cv0 = max(0.0f, min(1.0f, v0));
    immutable float cv1 = max(0.0f, min(1.0f, v1));
    er.coveragePct = max(0.0f, cu1 - cu0) * max(0.0f, cv1 - cv0) * 100.0f;
}

private bool isMeshAssetMissing(W)(
    ref W world,
    ref const Visual vis,
    const(SceneRenderer)* renderer
) @trusted {
    if (vis.assetPath.isNull)
        return true;
    immutable string assetPath = world.strings.get(vis.assetPath).idup;
    if (isProcShapeUri(assetPath)) {
        ArchShapeSpec spec;
        string procErr;
        return !parseArchShapeUri(assetPath, spec, procErr);
    }
    if (renderer !is null && renderer.valid())
        return renderer.isAssetFailed(vis.assetPath);

    if (assetPath.length == 0 || !exists(assetPath))
        return true;
    try {
        auto af = loadAssetFile(assetPath);
        if (af.kind != AssetKind.model)
            return true;
        immutable string gltf = af.renderGltfPath();
        return gltf.length == 0 || !exists(gltf);
    } catch (Exception) {
        return true;
    }
}

private string jsonEscape(scope const(char)[] s) pure @safe {
    auto buf = appender!string();
    foreach (char c; s) {
        switch (c) {
            case '"':  buf.put(`\"`); break;
            case '\\': buf.put(`\\`); break;
            case '\n': buf.put(`\n`); break;
            case '\r': buf.put(`\r`); break;
            case '\t': buf.put(`\t`); break;
            default:
                if (cast(ubyte) c < 0x20) {
                    formattedWrite(buf, `\u%04x`, cast(uint) c);
                } else {
                    buf.put(c);
                }
                break;
        }
    }
    return buf.data;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("world_oracle: projection, visibility, coverage, compact text and JSON")
@safe unittest {
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;
    import engine.ecs.scene_world : SceneWorld;
    import engine.runtime.builder : worldBuilder;

    SceneWorld world;
    world.ensureRegistered!Transform();
    world.ensureRegistered!Name();
    world.ensureRegistered!Visual();
    world.ensureRegistered!Camera3D();
    world.ensureRegistered!Light();
    world.ensureRegistered!PhysicsBody();
    world.ensureRegistered!SourceOrigin();

    auto b = worldBuilder(world, true);
    b.spawnCamera("main_cam").at(0.0f, 1.0f, 6.0f);
    b.spawnDirLight("sun").at(0.0f, 6.0f, 0.0f);
    b.spawn("Box").at(0.0f, 1.0f, 0.0f).cube(1.0f, 1.0f, 1.0f);
    b.spawn("LeftOff").at(-50.0f, 1.0f, 0.0f).cube(1.0f, 1.0f, 1.0f);
    b.spawn("BehindCam").at(0.0f, 1.0f, 20.0f).cube(1.0f, 1.0f, 1.0f);

    OracleOptions opts;
    opts.frame = 180;
    opts.timeSec = 3.0;
    opts.dt = 1.0f / 60.0f;
    opts.seed = 42;
    opts.draws = 3;

    auto rep = inspectWorld(world, opts);
    assert(rep.warnings.length == 0);
    assert(rep.metrics.totalEntities == 5);
    assert(rep.metrics.renderableEntities == 3);
    assert(rep.metrics.visibleEntities == 1);
    assert(rep.camera.hasSceneCamera);

    bool sawBox = false, sawLeft = false, sawBehind = false;
    foreach (ref e; rep.entities) {
        if (e.name() == "Box") {
            sawBox = true;
            assert(e.visibility == VisibilityStatus.visible);
            assert(e.screenU0 > 0.3f && e.screenU1 < 0.7f);
            assert(e.screenV0 > 0.3f && e.screenV1 < 0.7f);
            assert(e.coveragePct > 0.5f && e.coveragePct < 20.0f);
            assert(e.sourceFile() == "world_oracle.d");
            assert(e.sourceLine > 0);
        } else if (e.name() == "LeftOff") {
            sawLeft = true;
            assert(e.visibility == VisibilityStatus.offLeft);
        } else if (e.name() == "BehindCam") {
            sawBehind = true;
            assert(e.visibility == VisibilityStatus.offBehind);
        }
    }
    assert(sawBox && sawLeft && sawBehind);

    immutable string txt = formatOracleText(rep);
    assert(txt.canFind("[frame=180 t=3.00s dt=0.0167s seed=42]"));
    assert(txt.canFind("warnings: none"));
    assert(txt.canFind("[world_oracle.d:"));
    assert(txt.length < 1600);

    immutable string js = formatOracleJson(rep);
    auto parsed = () @trusted { return parseJSON(js); }();
    assert(parsed["frame"].integer == 180);
    assert(parsed["metrics"]["visible"].integer == 1);
}

@("world_oracle: all 8 anomaly detectors trigger reliably")
@safe unittest {
    import std.algorithm.searching : canFind;
    import engine.ecs.scene_world : SceneWorld;
    import engine.runtime.builder : worldBuilder;

    bool hasCode(ref const WorldReport rep, OracleWarningCode code) {
        return rep.warnings.canFind!(w => w.code == code);
    }

    {
        SceneWorld w;
        w.ensureRegistered!Transform();
        w.ensureRegistered!Name();
        w.ensureRegistered!Visual();
        w.ensureRegistered!Camera3D();
        w.ensureRegistered!Light();
        w.ensureRegistered!PhysicsBody();
        w.ensureRegistered!SourceOrigin();

        auto b = worldBuilder(w, true);
        b.spawn("NanEnt").at(float.nan, 0.0f, 0.0f).cube();
        b.spawn("ZeroEnt").at(0.0f, 0.0f, 100.0f).scale(0.0f, 1.0f, 1.0f).cube();
        b.spawn("Fallen").at(0.0f, -80.0f, 0.0f).cube().dynamicBox();
        b.spawn("MissingMesh").at(0.0f, 0.0f, 100.0f).mesh("assets/models/does_not_exist.asset.json");

        OracleOptions opts;
        opts.assertNoGc = true;
        opts.gcBytes = 128;
        auto rep = inspectWorld(w, opts);

        assert(hasCode(rep, OracleWarningCode.noCamera));
        assert(hasCode(rep, OracleWarningCode.noLights));
        assert(hasCode(rep, OracleWarningCode.nanTransform));
        assert(hasCode(rep, OracleWarningCode.zeroScale));
        assert(hasCode(rep, OracleWarningCode.fellOutOfWorld));
        assert(hasCode(rep, OracleWarningCode.missingAsset));
        assert(hasCode(rep, OracleWarningCode.allEntitiesOffscreen));
        assert(hasCode(rep, OracleWarningCode.gcAllocation));
    }

    {
        SceneWorld w;
        w.ensureRegistered!Transform();
        w.ensureRegistered!Name();
        w.ensureRegistered!Visual();
        w.ensureRegistered!Camera3D();
        w.ensureRegistered!Light();
        w.ensureRegistered!PhysicsBody();
        w.ensureRegistered!SourceOrigin();

        auto b = worldBuilder(w, true);
        b.spawnCamera("cam").at(0.0f, 0.0f, 0.0f);
        b.spawnDirLight("sun");
        b.spawn("Wall").at(0.0f, 0.0f, 0.0f).cube(2.0f, 2.0f, 2.0f);

        auto rep = inspectWorld(w);
        assert(hasCode(rep, OracleWarningCode.cameraClipping));
    }
}
