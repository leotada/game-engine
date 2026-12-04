/// Color-pass submission (`begin`, `draw*`, `drawSkinned`, `end`) for `Scene3DTextured`.
module engine.scene.textured.draw;

import bindings.wgpu;
import engine.core.log : warn;
import engine.devtools.profiler : profileCount, profileZone;
import engine.gpu.buffer : updateBuffer;
import engine.gpu.clustered : computeClusterZParams;
import engine.gpu.gpu_profiler : gpuFrameScope, gpuScope;
import engine.gpu.pipeline : DecalReceiver, TexInstanceData;
import engine.gpu.post : PostSceneCamera;
import engine.gpu.renderer : FrameContext, SnapshotParts;
import engine.gpu.skinned : SkinnedMesh;
import engine.gpu.static_cull : INDIRECT_STRIDE, MeshPool;
import engine.graphics.lod : LOD_NONE, selectLod;
import engine.graphics.material : Material;
import engine.graphics.texmesh : TexMesh;
import engine.graphics.types : Color4;
import engine.math.bounds : BoundingSphere, maxAxisScale;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.camera : Camera;
import engine.scene.pipeline_warmup : CreateSite;
import engine.scene.static_instances : StaticInstanceBuffer;
import engine.scene.textured.batching : ensureBatchUploaded, ensureSkinPalettesUploaded, findOrAdd,
    findOrAddSkinned, uploadPendingBatches;
import engine.scene.textured.culling : collectStaticRuns, cullStaticGpu, prepareBatch;
import engine.scene.textured.lifecycle : setSceneSnapshotViews;
import engine.scene.textured.lights : ensureLocalLightStorageUploaded;
import engine.scene.textured.pipelines : batchState, drawState, pipelineFor, skinnedPipelineFor;
import engine.scene.textured.state;
import engine.scene.textured.types;

@safe:

package(engine.scene) void beginScene(ref Scene3DState s, ref const Camera camera) @trusted {
    auto zBegin = profileZone!"scene.begin"();
    s.lodCameraPos = camera.position;
    s.lodFovY = camera.fovY;
    s.frameCamera = camera;
    immutable vp = camera.viewProjection();
    s.cameraFrustum = Frustum.fromViewProj(vp);
    s.frameStats = RenderStats.init;
    s.frameSerial++;
    s.sharedStaging.clear();
    s.sharedFlushed = 0;
    s.frameData.viewProj = vp.m;
    s.frameData.invViewProj = vp.inverse().m;
    s.frameData.cameraPos = [camera.position.x, camera.position.y, camera.position.z];
    immutable fwd = (camera.target - camera.position).normalized();
    s.frameData.cameraForward = [fwd.x, fwd.y, fwd.z];
    s.frameData.cameraNear = camera.near;
    s.frameData.cameraFar = camera.far;
    s.frameData.viewportSize = [s.lodScreenHeight * camera.aspect, s.lodScreenHeight];
    s.frameData.viewportRect = [0.0f, 0.0f, s.frameData.viewportSize[0], s.frameData.viewportSize[1]];
    s.frameData.clusterZParams = computeClusterZParams(camera.near, camera.far);
    s.frameData.clusteredFlags = s.clusteredEnabled ? 1u : 0u;
    updateBuffer(s.queue, s.frameUniformBuf, (&s.frameData)[0 .. 1]);

    s.batchCount = 0;
    s.batchMap.reset();
    s.staticCount = 0;
    s.gpuCameraCulled = 0;
    s.skinPaletteStaging.clear();
    s.skinPalettesUploaded = false;
}

package(engine.scene) void submitStatic(ref Scene3DState s, ref StaticInstanceBuffer sib) nothrow @nogc @trusted {
    if (sib.instanceBuf is null || sib.ranges.length == 0) return;
    if (s.staticCount >= MAX_STATIC_SUBMISSIONS) {
        warn("Scene3DTextured: too many static submissions this frame");
        return;
    }
    if (sib.gpuCulled) sib.refreshGpuGroups();
    s.staticBufs[s.staticCount++] = &sib;
}

package(engine.scene) void drawMatrix(ref Scene3DState s, ref TexMesh mesh, ref Material material, Mat4 model, Color4 tint,
                                      float[4] custom, ubyte lod, DecalReceiver decals = DecalReceiver.init) nothrow @nogc {
    if (lod == LOD_AUTO)
        lod = autoLod(s, mesh, model);
    else if (mesh.lodLevels <= 1)
        lod = 0;
    auto b = findOrAdd(s, mesh, material, lod);
    if (b is null) return;
    b.instances.put(TexInstanceData(model.m, tint.toArray(), custom, decals));
}

package(engine.scene) void drawSkinned(ref Scene3DState s, ref SkinnedMesh mesh, ref Material material, Mat4 model, Color4 tint,
                                       scope const(Mat4)[] palette, BoundingSphere modelPoseSphere,
                                       float[4] custom = [1.0f, 0.0f, 0.0f, 0.0f],
                                       DecalReceiver decals = DecalReceiver.init) nothrow @nogc {
    if (!mesh.valid) return;
    auto b = findOrAddSkinned(s, mesh, material);
    if (b is null) return;

    immutable size_t need = palette.length > 0 ? palette.length : 1;
    uint palOffset = 0;
    if (s.skinPaletteStaging.length + need <= MAX_SKIN_PALETTE_MATRICES) {
        palOffset = cast(uint) s.skinPaletteStaging.length;
        if (palette.length > 0) {
            foreach (ref m; palette)
                s.skinPaletteStaging.put(m);
        } else {
            s.skinPaletteStaging.put(Mat4.identity());
        }
    } else if (!s.warnedSkinPaletteOverflow) {
        warn("Scene3DTextured: skin palette buffer exceeded ", MAX_SKIN_PALETTE_MATRICES, " matrices");
        s.warnedSkinPaletteOverflow = true;
    }

    immutable ws = modelPoseSphere.transformed(model);
    TexInstanceData inst = TexInstanceData(model.m, tint.toArray(), custom, decals);
    inst.model[3] = packSkinnedOffsetAndRadius(palOffset, ws.radius);
    inst.model[7] = ws.center.x;
    inst.model[11] = ws.center.y;
    inst.model[15] = ws.center.z;
    b.instances.put(inst);
}

package(engine.scene) ubyte autoLod(ref const Scene3DState s, ref const TexMesh mesh, ref const Mat4 model) nothrow @nogc {
    auto errors = mesh.lodErrorList();
    if (errors.length == 0) return 0;
    immutable c = mesh.localSphere.transformed(model).center;
    immutable d = Vec3(c.x - s.lodCameraPos.x, c.y - s.lodCameraPos.y, c.z - s.lodCameraPos.z).length();
    return selectLod(errors, LOD_NONE, mesh.lodMeshScale, maxAxisScale(model), d,
                     s.lodFovY, s.lodScreenHeight, s.lodBias);
}

package(engine.scene) void endScene(ref Scene3DState s, ref FrameContext frame) @trusted {
    import std.algorithm.sorting : sort;

    if (!frame.valid) return;
    s.createSite = CreateSite.end;
    auto zEnd = profileZone!"scene.end"();
    auto zUniforms = profileZone!"scene.end.uniforms"();

    immutable float[4] vpRect = frame.activeViewportRect();
    s.frameData.viewportRect = vpRect;
    if (frame.owner !is null && frame.owner.needsSceneCamera) {
        immutable sceneCam = PostSceneCamera.make(s.frameCamera, vpRect, s.frameData.time);
        frame.owner.setSceneCamera(sceneCam);
    }
    s.frameData.clusterZParams = computeClusterZParams(s.frameCamera.near, s.frameCamera.far);
    s.frameData.clusteredFlags = s.clusteredEnabled ? 1u : 0u;
    if (s.localLightsDirty) {
        ensureLocalLightStorageUploaded(s);
    }
    s.frameData.decalCount = s.decalCount;
    updateBuffer(s.queue, s.frameUniformBuf, (&s.frameData)[0 .. 1]);
    zUniforms.close();

    if (s.decalCount > 0 || (s.clusteredEnabled && (s.frameData.pointCount > 0 || s.frameData.spotCount > 0))) {
        auto zCluster = profileZone!"scene.end.clusterCull"();
        frame.suspendScenePass();
        auto gCluster = gpuScope!"gpu.clusterCull"(frame.encoder);
        s.clusterCuller.encode(
            frame.encoder, s.queue,
            s.pointLightsBuf, s.pointLightBufCap * GpuPointLightUbo.sizeof,
            s.spotLightsBuf, s.spotLightBufCap * GpuSpotLightUbo.sizeof,
            s.lightBufGen,
            s.frameCamera, s.frameData.pointCount, s.frameData.spotCount,
            s.decalBuf, s.decalBufBytes, s.decalCount);
        gCluster.close();
        frame.resumeScenePass();
    }

    bool cullPending = false;
    foreach (i, sib; s.staticBufs[0 .. s.staticCount])
        if (i >= s.gpuCameraCulled && sib.gpuCulled) cullPending = true;
    if (cullPending) {
        frame.suspendScenePass();
        cullStaticGpu(s, frame.encoder, true, 0, false);
        frame.resumeScenePass();
    }

    auto zSkin = profileZone!"scene.end.skinUpload"();
    ensureSkinPalettesUploaded(s);
    zSkin.close();
    setSceneSnapshotViews(s, s.defaultSceneColorView, s.defaultShadow2dView);
    frame.setBindGroup(0, s.frameBindGroup);
    frame.setBindGroup(2, s.iblBindGroup);

    immutable cam = Vec3(s.frameData.cameraPos[0], s.frameData.cameraPos[1], s.frameData.cameraPos[2]);
    static float distSq(ref const TexInstanceData d, Vec3 c) pure nothrow @nogc {
        immutable dx = d.model[12] - c.x, dy = d.model[13] - c.y, dz = d.model[14] - c.z;
        return dx * dx + dy * dy + dz * dz;
    }

    auto zPrepare = profileZone!"scene.end.prepare"();
    foreach (ref b; s.batches[0 .. s.batchCount]) {
        b.aoPrepass = false;
        if (b.instances.length == 0) continue;
        prepareBatch(s, b, null);
        s.frameStats.batches++;
        s.frameStats.instancesSubmitted += cast(uint) b.instances.length;
        s.frameStats.instancesVisible += b.colorCount;
    }
    uploadPendingBatches(s);
    zPrepare.close();

    uint orderCount = 0;
    bool snapshotTaken = false;
    bool sceneDirtySinceSnapshot = false;
    bool softDepthReady = false;
    immutable aoPass = frame.owner !is null && frame.owner.aoAvailable;
    bool aoPrepassDrawn = false;
    s.ambientAlphaPass = !aoPass ? 0 : frame.owner.ambientOcclusion.treatDefaultBlendAsOpaque ? 2 : 1;
    static foreach (pass; 0 .. 4) {{
        enum string passName = ["opaque", "ssr", "alpha", "additive"][pass];
        s.createSite = cast(CreateSite) (CreateSite.opaque + pass);
        auto zPass = profileZone!("scene.end." ~ passName)();
        auto gPass = gpuFrameScope!("gpu.scene." ~ passName)(frame);
        auto zSort = profileZone!("scene.end." ~ passName ~ ".sort")();
        orderCount = 0;
        foreach (i, ref b; s.batches[0 .. s.batchCount]) {
            if (b.colorCount == 0) continue;
            immutable p = renderPassOf(*b.material);
            if (p != pass) continue;
            if (pass == 2) {
                b.instances[b.colorFirst .. b.colorFirst + b.colorCount]
                    .sort!((x, y) => distSq(x, cam) > distSq(y, cam));
                b.uploaded = false;
                s.sortFarthest[i] = distSq(b.instances[b.colorFirst], cam);
            }
            s.sortOrder[orderCount++] = cast(uint) i;
        }
        if (pass == 1 && orderCount > 0 && frame.owner !is null) {
            frame.owner.snapshotOpaque(frame);
            snapshotTaken = true;
            sceneDirtySinceSnapshot = false;
            setSceneSnapshotViews(s, frame.owner.opaqueColorView(), frame.owner.opaqueDepthView());
            frame.setBindGroup(0, s.frameBindGroup);
            frame.setBindGroup(2, s.iblBindGroup);
        } else if (pass == 2) {
            s.sortOrder[0 .. orderCount].sort!((x, y) => s.sortFarthest[x] > s.sortFarthest[y]);
            bool hasTransmissive = false;
            foreach (idx; s.sortOrder[0 .. orderCount]) {
                if (s.batches[idx].material.transmissive) {
                    hasTransmissive = true;
                    break;
                }
            }
            if (hasTransmissive && frame.owner !is null && (!snapshotTaken || sceneDirtySinceSnapshot)) {
                frame.owner.snapshotOpaque(frame);
                snapshotTaken = true;
                sceneDirtySinceSnapshot = false;
                setSceneSnapshotViews(s, frame.owner.opaqueColorView(), frame.owner.opaqueDepthView());
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
                softDepthReady = true;
            }
        }
        static if (pass >= 2) {
            bool hasSoft = false;
            foreach (idx; s.sortOrder[0 .. orderCount])
                if (s.batches[idx].material.soft) { hasSoft = true; break; }
            if (hasSoft && !softDepthReady && frame.owner !is null) {
                frame.owner.snapshotOpaque(frame, SnapshotParts.depth);
                softDepthReady = true;
                setSceneSnapshotViews(s, snapshotTaken ? frame.owner.opaqueColorView() : s.defaultSceneColorView,
                                      frame.owner.opaqueDepthView());
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
            }
        }
        zSort.close();
        {
            auto zDraw = profileZone!("scene.end." ~ passName ~ ".batches")();
            auto gDraw = gpuFrameScope!("gpu.scene." ~ passName ~ ".batches")(frame);
            foreach (idx; s.sortOrder[0 .. orderCount]) {
                drawBatch(s, frame, s.batches[idx]);
                sceneDirtySinceSnapshot = true;
            }
        }
        if (pass == 0) {
            {
                s.createSite = CreateSite.opaqueStatic;
                auto zStatic = profileZone!"scene.end.opaque.static"();
                auto gStatic = gpuFrameScope!"gpu.scene.opaque.static"(frame);
                foreach (sib; s.staticBufs[0 .. s.staticCount]) {
                    if (sib.gpuCulled) drawStaticGpu(s, frame, *sib);
                    else drawStatic(s, frame, *sib);
                    sceneDirtySinceSnapshot = true;
                }
            }
            {
                auto zHooks = profileZone!"scene.end.opaque.hooks"();
                auto gHooks = gpuFrameScope!"gpu.scene.opaque.hooks"(frame);
                foreach (hook; s.opaqueHooks[0 .. s.opaqueHookCount]) {
                    hook(frame);
                    sceneDirtySinceSnapshot = true;
                }
            }
            if (aoPass && frame.owner.ambientOcclusion.ssrMaterials) {
                s.createSite = CreateSite.ssrPrepass;
                auto zPre = profileZone!"scene.end.opaque.ssrPrepass"();
                auto gPre = gpuFrameScope!"gpu.scene.opaque.ssrPrepass"(frame);
                foreach (ref b; s.batches[0 .. s.batchCount]) {
                    if (b.colorCount == 0 || renderPassOf(*b.material) != 1) continue;
                    if (!drawState(s, *b.material).ambientAlpha) continue;
                    drawBatch(s, frame, b);
                    b.aoPrepass = true;
                    aoPrepassDrawn = true;
                }
            }
            s.ambientAlphaPass = 0;
            if (aoPass) {
                frame.owner.applyAmbientOcclusion(frame, s.frameCamera, s.frameData.viewportRect);
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
            }
            {
                auto zHooks = profileZone!"scene.end.opaque.postHooks"();
                auto gHooks = gpuFrameScope!"gpu.scene.opaque.postHooks"(frame);
                foreach (hook; s.postOpaqueHooks[0 .. s.postOpaqueHookCount]) {
                    hook(frame);
                    sceneDirtySinceSnapshot = true;
                }
            }
            if (s.skyEnabled) {
                auto zSky = profileZone!"scene.end.opaque.sky"();
                auto gSky = gpuFrameScope!"gpu.scene.opaque.sky"(frame);
                s.sky.draw(frame, s.frameBindGroup);
                sceneDirtySinceSnapshot = true;
            }
            if (s.opaqueHookCount > 0 || s.postOpaqueHookCount > 0) {
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
            }
        } else if (pass == 1) {
            if (aoPrepassDrawn) {
                frame.owner.reapplyAmbientOcclusion(frame, s.frameData.viewportRect);
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
            }
            auto zHooks = profileZone!"scene.end.ssr.transparentHooks"();
            auto gHooks = gpuFrameScope!"gpu.scene.ssr.transparentHooks"(frame);
            foreach (hook; s.transparentHooks[0 .. s.transparentHookCount]) {
                hook(frame);
                sceneDirtySinceSnapshot = true;
            }
            if (s.transparentHookCount > 0) {
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
            }
            if (frame.owner !is null && frame.owner.volumetricsAvailable) {
                frame.owner.applyVolumetrics(frame, s.frameCamera, s.frameData.viewportRect,
                                             s.pipeline.frameBindGroupLayout, s.frameBindGroup);
                frame.setBindGroup(0, s.frameBindGroup);
                frame.setBindGroup(2, s.iblBindGroup);
                sceneDirtySinceSnapshot = true;
            }
        }
    }}
    setSceneSnapshotViews(s, s.defaultSceneColorView, s.defaultShadow2dView);
    s.createSite = CreateSite.setup;
    s.frameStats.pipelinesOnDemand += s.onDemandPending;
    profileCount!"scene.count.pipelinesOnDemand"(s.onDemandPending);
    s.onDemandPending = 0;
}

package(engine.scene) void drawBatch(ref Scene3DState s, ref FrameContext frame, ref Batch b) @trusted {
    ensureBatchUploaded(s, b);

    if (b.skinnedMesh !is null) {
        immutable colored = b.skinnedMesh.hasVertexColors;
        auto pipe = skinnedPipelineFor(s, batchState(s, b), colored);
        if (pipe is null) return;
        frame.setPipeline(pipe);
        frame.setBindGroup(1, b.material.bindGroup);
        frame.setBindGroup(3, s.skinPaletteBg);
        frame.setVertexBuffer(0, b.skinnedMesh.vertexBuffer, b.skinnedMesh.vertexBufSize);
        if (colored) frame.setVertexBuffer(2, b.skinnedMesh.colorBuffer, b.skinnedMesh.vertexCount * 4UL);
        frame.setVertexBuffer(1, s.sharedInstBuf, s.sharedCapacity * TexInstanceData.sizeof);
        frame.setIndexBuffer(b.skinnedMesh.indexBuffer, b.skinnedMesh.indexFormat, b.skinnedMesh.indexBufSize);
        frame.drawIndexed(b.skinnedMesh.indexCount, b.colorCount, 0, 0, b.base + b.colorFirst);
        s.frameStats.drawCalls++;
        s.frameStats.lodHistogram[0] += b.colorCount;
        return;
    }

    immutable tangent = b.mesh.vertexStride == 48;
    auto pipe = pipelineFor(s, b.material.surfaceShader, batchState(s, b), tangent, b.mesh.hasVertexColors);
    if (pipe is null) return;
    frame.setPipeline(pipe);
    frame.setBindGroup(1, b.material.bindGroup);
    frame.setVertexBuffer(0, b.mesh.vertexBuffer, b.mesh.vertexBufSize);
    if (b.mesh.hasVertexColors) frame.setVertexBuffer(2, b.mesh.colorBuffer, b.mesh.vertexBufSize / b.mesh.vertexStride * 4);
    frame.setVertexBuffer(1, s.sharedInstBuf, s.sharedCapacity * TexInstanceData.sizeof);
    frame.setIndexBuffer(b.mesh.indexBuffer, b.mesh.indexFormat, b.mesh.indexBufSize);
    immutable range = b.mesh.colorLodRange(b.lod);
    frame.drawIndexed(range.count, b.colorCount, range.first, 0, b.base + b.colorFirst);
    s.frameStats.drawCalls++;
    s.frameStats.lodHistogram[b.lod < 3 ? b.lod : 3] += b.colorCount;
}

package(engine.scene) void drawStaticGpu(ref Scene3DState s, ref FrameContext frame, ref StaticInstanceBuffer sib) @trusted {
    auto d = &sib.gpuData;
    frame.setVertexBuffer(1, d.views[0].visible, sib.instanceCount * TexInstanceData.sizeof);
    size_t i = 0;
    while (i < d.order.length) {
        immutable gi = d.order[i];
        auto mesh = sib.meshes[sib.groups[d.partGroup[gi]].mesh];
        auto mat = sib.materials[sib.groups[d.partGroup[gi]].material];
        immutable first = d.groups[gi].firstArg;
        uint count = 0;
        for (; i < d.order.length; i++) {
            immutable gj = d.order[i];
            auto mj = sib.meshes[sib.groups[d.partGroup[gj]].mesh];
            if (sib.materials[sib.groups[d.partGroup[gj]].material] !is mat || mj.vertexStride != mesh.vertexStride
                    || mj.hasVertexColors != mesh.hasVertexColors || mj.closed != mesh.closed
                    || mj.indexFormat != mesh.indexFormat)
                break;
            count += d.groups[gj].lodLevels > 1 ? d.groups[gj].lodLevels : 1;
        }
        auto pipe = pipelineFor(s, mat.surfaceShader, drawState(s, *mat, mesh.closed), mesh.vertexStride == 48,
                                mesh.hasVertexColors);
        if (pipe is null) continue;
        immutable si = MeshPool.strideIndex(mesh.vertexStride), fi = MeshPool.formatIndex(mesh.indexFormat);
        frame.setPipeline(pipe);
        frame.setBindGroup(1, mat.bindGroup);
        frame.setVertexBuffer(0, d.pool.vertices[si], d.pool.vertexBytes[si]);
        if (mesh.hasVertexColors) frame.setVertexBuffer(2, d.pool.colors[si], d.pool.colorBytes[si]);
        frame.setIndexBuffer(d.pool.indices[fi], mesh.indexFormat, d.pool.indexBytes[fi]);
        wgpuRenderPassEncoderMultiDrawIndexedIndirect(frame.pass, d.views[0].args,
            first * cast(ulong) INDIRECT_STRIDE, count);
        s.frameStats.drawCalls++;
        s.frameStats.staticMultiDraws++;
        s.frameStats.staticRangesDrawn += count;
    }
}

package(engine.scene) void drawStatic(ref Scene3DState s, ref FrameContext frame, ref StaticInstanceBuffer sib) @trusted {
    immutable n = collectStaticRuns(s, sib, s.cameraFrustum, true);
    uint boundGroup = uint.max;
    bool groupDrawable = false;
    bool instancesBound = false;
    foreach (ref run; s.staticRuns[0 .. n]) {
        auto g = &sib.groups[run.group];
        auto mesh = sib.meshes[g.mesh];
        if (run.group != boundGroup) {
            boundGroup = run.group;
            auto mat = sib.materials[g.material];
            immutable tangent = mesh.vertexStride == 48;
            auto pipe = pipelineFor(s, mat.surfaceShader, drawState(s, *mat, mesh.closed), tangent, mesh.hasVertexColors);
            groupDrawable = pipe !is null;
            if (!groupDrawable) continue;
            frame.setPipeline(pipe);
            frame.setBindGroup(1, mat.bindGroup);
            frame.setVertexBuffer(0, mesh.vertexBuffer, mesh.vertexBufSize);
            if (mesh.hasVertexColors)
                frame.setVertexBuffer(2, mesh.colorBuffer, mesh.vertexBufSize / mesh.vertexStride * 4);
            if (!instancesBound) {
                frame.setVertexBuffer(1, sib.instanceBuf, sib.instanceCount * TexInstanceData.sizeof);
                instancesBound = true;
            }
            frame.setIndexBuffer(mesh.indexBuffer, mesh.indexFormat, mesh.indexBufSize);
        } else if (!groupDrawable) {
            continue;
        }
        immutable range = mesh.colorLodRange(run.lod);
        frame.drawIndexed(range.count, run.count, range.first, 0, run.firstInstance);
        s.frameStats.drawCalls++;
        s.frameStats.staticRangesDrawn++;
        s.frameStats.staticInstancesVisible += run.count;
        s.frameStats.lodHistogram[run.lod < 3 ? run.lod : 3] += run.count;
    }
}
