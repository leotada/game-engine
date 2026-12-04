/// Frustum, distance, local-caster, static-instance, and GPU culling helpers.
module engine.scene.textured.culling;

import core.time : MonoTime;

import bindings.wgpu;
import engine.devtools.profiler : profileZone;
import engine.gpu.buffer : createDynamicVertexBuffer, destroyBuffer;
import engine.gpu.gpu_profiler : gpuScope;
import engine.gpu.pipeline : TexInstanceData;
import engine.gpu.static_cull : CULL_DISTANCE, CULL_SHADOW, CullViewUbo, StaticGpuData;
import engine.graphics.lod : projectedPixels;
import engine.math.bounds : BoundingSphere;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.cascades : ReceiverCull;
import engine.scene.pipeline_warmup : MeshLayout, PipelineKind;
import engine.scene.static_instances : collectVisibleRuns, markVisibleCells, StaticInstanceBuffer, StaticViewParams;
import engine.scene.textured.pipelines : notePipelineCreated, shadowKey;
import engine.scene.textured.state;
import engine.scene.textured.types;

@safe:

package(engine.scene) void prepareBatch(ref Scene3DState s, ref Batch b, scope const(Frustum)* light) nothrow @nogc {
    if (b.prepared) return;
    b.prepared = true;
    b.uploaded = false;
    immutable n = cast(uint) b.instances.length;
    immutable bool isSkinned = b.skinnedMesh !is null;
    immutable bool hasBounds = isSkinned ? b.skinnedMesh.hasBounds : (b.mesh !is null && b.mesh.hasBounds);
    if (!s.cullingEnabled || !hasBounds || n == 0) {
        b.colorFirst = 0;
        b.colorCount = n;
        b.dirFirst = 0;
        b.dirCount = n;
        return;
    }
    immutable local = isSkinned ? BoundingSphere.init : b.mesh.localSphere;
    s.partitionClasses.resize(n);
    s.partitionScratch.resize(n);
    foreach (i, ref inst; b.instances[]) {
        BoundingSphere ws;
        if (isSkinned) {
            ws = unpackSkinnedWorldSphere(inst);
        } else {
            Mat4 model;
            model.m = inst.model;
            ws = local.transformed(model);
        }
        immutable bool cam = s.cameraFrustum.intersectsSphere(ws) && passesDistanceCull(s, ws);
        immutable bool lit = light !is null && light.intersectsSphere(ws);
        s.partitionClasses[i] = cam ? (lit ? 1 : 0) : (lit ? 2 : 3);
    }
    immutable counts = partitionByClass(b.instances[], s.partitionClasses[], s.partitionScratch[]);
    b.colorFirst = 0;
    b.colorCount = counts[0] + counts[1];
    if (light !is null) {
        b.dirFirst = counts[0];
        b.dirCount = counts[1] + counts[2];
    } else {
        b.dirFirst = 0;
        b.dirCount = n;
    }
}

package(engine.scene) bool passesDistanceCull(ref const Scene3DState s, BoundingSphere ws) nothrow @nogc {
    if (s.cullMaxDistance <= 0 && s.cullMinPixels <= 0) return true;
    immutable d = (ws.center - s.lodCameraPos).length();
    if (s.cullMaxDistance > 0 && d - ws.radius > s.cullMaxDistance) return false;
    if (s.cullMinPixels > 0 && d > ws.radius
            && projectedPixels(2 * ws.radius, d, s.lodFovY, s.lodScreenHeight) < s.cullMinPixels)
        return false;
    return true;
}

package(engine.scene) void gatherLocalCasters(ref Scene3DState s, scope const(uint)[] slots, Vec3 lightPos, float range,
                                              scope const(ReceiverCull)[] receivers = null) nothrow @nogc {
    Frustum[6] views;
    foreach (k, slot; slots) {
        Mat4 vp;
        import core.stdc.string : memcpy;
        () @trusted { memcpy(vp.m.ptr, s.shadowVpStaging.ptr + slot * SHADOW_VP_STRIDE, 64); }();
        views[k] = Frustum.fromViewProj(vp);
        s.localCulled[slot] = true;
    }
    CasterRange[6] ranges;
    foreach (bi, ref b; s.batches[0 .. s.batchCount]) {
        if (b.instances.length == 0 || !b.material.renderState.depthWrite) continue;
        immutable bool hasBounds = b.skinnedMesh !is null
            ? b.skinnedMesh.hasBounds : (b.mesh !is null && b.mesh.hasBounds);
        if (!s.cullingEnabled || !hasBounds) {
            foreach (slot; slots) s.casterRanges[slot * s.batchCount + bi] = CasterRange(0, 0, true);
            continue;
        }
        immutable localSphere = b.mesh !is null ? b.mesh.localSphere : BoundingSphere.init;
        gatherLightCasters(b.instances[], localSphere, lightPos, range, views[0 .. slots.length],
                           s.casterStaging, ranges[0 .. slots.length], s.casterCandidates, s.casterSpheres,
                           b.skinnedMesh !is null, receivers);
        foreach (k, slot; slots) s.casterRanges[slot * s.batchCount + bi] = ranges[k];
    }
}

package(engine.scene) void uploadCasterStaging(ref Scene3DState s) nothrow @nogc @trusted {
    if (s.casterStaging.length == 0) return;
    if (s.casterStaging.length > s.casterCapacity) {
        size_t cap = s.casterCapacity ? s.casterCapacity : 256;
        while (cap < s.casterStaging.length) cap *= 2;
        destroyBuffer(s.casterBuf);
        s.casterBuf = createDynamicVertexBuffer(s.device, cap * TexInstanceData.sizeof);
        s.casterCapacity = cap;
    }
    wgpuQueueWriteBuffer(s.queue, s.casterBuf, 0, s.casterStaging[].ptr,
                         s.casterStaging.length * TexInstanceData.sizeof);
}

package(engine.scene) StaticViewParams staticView(ref const Scene3DState s, bool distanceCull) nothrow @nogc {
    StaticViewParams v;
    v.cameraPos = s.lodCameraPos;
    v.fovY = s.lodFovY;
    v.screenHeight = s.lodScreenHeight;
    v.lodBias = s.lodBias;
    v.distanceCull = distanceCull;
    return v;
}

package(engine.scene) size_t collectStaticRuns(ref Scene3DState s, ref StaticInstanceBuffer sib, ref const Frustum f,
                                                bool distanceCull, const(ReceiverCull)* receiver = null) nothrow @nogc {
    if (s.staticRuns.length < sib.ranges.length) s.staticRuns.resize(sib.ranges.length);
    if (s.staticCellVisible.length < sib.cellBounds.length) s.staticCellVisible.resize(sib.cellBounds.length);
    auto view = staticView(s, distanceCull);
    if (receiver !is null) {
        view.receiverCull = true;
        view.receiver = *receiver;
    }
    markVisibleCells(sib.cellBounds, f, s.staticCellVisible[], view);
    return collectVisibleRuns(sib.groups, sib.ranges, f, view, s.staticRuns[],
                              s.staticCellVisible[0 .. sib.cellBounds.length]);
}

package(engine.scene) void cullStaticGpu(ref Scene3DState s, WGPUCommandEncoder encoder, bool camera, uint shadowViews, bool cascaded) nothrow @nogc @trusted {
    import core.stdc.string : memcpy;
    StaticGpuData*[MAX_STATIC_SUBMISSIONS] data;
    uint n = 0, pending = 0;
    foreach (i, sib; s.staticBufs[0 .. s.staticCount]) {
        if (!sib.gpuCulled) continue;
        if (i >= s.gpuCameraCulled) pending++;
        data[n++] = &sib.gpuData;
    }
    if (n == 0) return;
    auto zCull = profileZone!"scene.staticCull"();
    auto gCull = gpuScope!"gpu.staticCull"(encoder);
    if (!s.staticCuller.ready) {
        immutable t0 = MonoTime.currTime;
        s.staticCuller.init(s.device, s.queue);
        notePipelineCreated(s, shadowKey(PipelineKind.staticCull, 0, MeshLayout.stride32, false), t0);
    }
    if (camera && pending > 0) {
        auto u = CullViewUbo.make(s.cameraFrustum, s.lodCameraPos, s.lodBias, s.lodFovY, s.lodScreenHeight,
                                  CULL_DISTANCE, null);
        s.staticCuller.setView(0, u);
        s.staticCuller.encode(encoder, data[n - pending .. n], 0, 1);
        s.gpuCameraCulled = s.staticCount;
    }
    if (shadowViews == 0) return;
    foreach (v; 0 .. shadowViews) {
        Mat4 vp;
        memcpy(vp.m.ptr, s.shadowVpStaging.ptr + v * SHADOW_VP_STRIDE, 64);
        immutable f = Frustum.fromViewProj(vp);
        auto u = CullViewUbo.make(f, s.lodCameraPos, s.lodBias, s.lodFovY, s.lodScreenHeight,
            CULL_DISTANCE | CULL_SHADOW,
            cascaded && s.cascadeReceiverCulling ? &s.cascadeReceivers[v] : null);
        s.staticCuller.setView(1 + v, u);
    }
    s.staticCuller.encode(encoder, data[0 .. n], 1, shadowViews);
}
