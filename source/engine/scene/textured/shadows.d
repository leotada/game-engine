/// Directional, CSM, point, and spot shadow passes + thin-wall/displaced/table casters.
module engine.scene.textured.shadows;

import core.time : MonoTime;

import bindings.wgpu;
import engine.devtools.profiler : profileZone;
import engine.gpu.buffer : updateBuffer;
import engine.gpu.gpu_profiler : gpuScope;
import engine.gpu.pipeline : TexInstanceData;
import engine.gpu.renderer : FrameContext;
import engine.gpu.shaders : DisplaceKind;
import engine.gpu.shadow : beginShadowPassView, createSurfaceShadowPipeline, endShadowPass,
    pointLightFaceVPs, PointShadowMap, ShadowMap, SpotShadowMap, spotLightVPFromCone;
import engine.gpu.static_cull : INDIRECT_STRIDE, MeshPool;
import engine.graphics.material : drawsBackFaces, Material;
import engine.graphics.texmesh : ShadowLodDraw, TexMesh;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.cascades : buildCascades, cascadeReceiverCull, MAX_CASCADES, ReceiverCull;
import engine.scene.light :
    DIR_SHADOW_RESOLUTION, GpuDirLight, GpuPointLight, GpuSpotLight,
    LIGHT_SHADOW_NEAR, LightSet, MAX_POINT_LIGHTS, MAX_POINT_SHADOW_CASTERS,
    MAX_SPOT_LIGHTS, MAX_SPOT_SHADOW_CASTERS, POINT_SHADOW_RESOLUTION, SPOT_SHADOW_RESOLUTION;
import engine.scene.pipeline_warmup : CreateSite, MeshLayout, PipelineKind;
import engine.scene.static_instances : StaticInstanceBuffer;
import engine.scene.textured.batching : ensureSkinPalettesUploaded, uploadPendingBatches;
import engine.scene.textured.culling : collectStaticRuns, cullStaticGpu, gatherLocalCasters, prepareBatch, uploadCasterStaging;
import engine.scene.textured.lights : setLightsSlices;
import engine.scene.textured.pipelines : ensureShadowResources, maskedShadowPipeline, notePipelineCreated, shadowKey;
import engine.scene.textured.state;
import engine.scene.textured.types;

@safe:

package(engine.scene) void renderShadowsAuto(ref Scene3DState s, ref FrameContext frame,
                                             ref const GpuDirLight dirLight,
                                             bool dirEnabled,
                                             float shadowBias,
                                             scope const(GpuPointLight)[] points,
                                             scope const(GpuSpotLight)[] spots) @trusted {
    s.createSite = CreateSite.shadows;
    scope (exit) s.createSite = CreateSite.setup;
    ShadowMap* dirPtr = null;
    bool cascaded = false;
    if (dirEnabled && dirLight.castShadows) {
        immutable cs = dirLight.cascades;
        cascaded = cs.count > 0;
        immutable uint layers = cascaded ? (cs.count > MAX_CASCADES ? MAX_CASCADES : cs.count) : 1;
        immutable uint res = cascaded && cs.resolution ? cs.resolution : DIR_SHADOW_RESOLUTION;
        if (s.hasOwnedDirShadow && (s.ownedDirShadow.layers != layers || s.ownedDirShadow.resolution != res)) {
            s.ownedDirShadow.destroy();
            s.hasOwnedDirShadow = false;
        }
        if (!s.hasOwnedDirShadow) {
            s.ownedDirShadow = ShadowMap.createForDevice(s.device, res, layers);
            s.hasOwnedDirShadow = true;
        }
        dirPtr = &s.ownedDirShadow;
        s.cascadeReceiverCulling = false;
        if (cascaded) {
            s.cascadeSet = buildCascades(s.frameCamera, dirLight.direction, cs);
            s.cascadeBlend = cs.blendFraction;
            if (cs.receiverCulling) {
                foreach (c; 0 .. s.cascadeSet.count)
                    s.cascadeReceivers[c] = cascadeReceiverCull(s.frameCamera, s.cascadeSet, c,
                                                                dirLight.direction, cs.receiverDrop);
                s.cascadeReceiverCulling = true;
            }
        }
    }

    PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointPtrs;
    uint pUsed = 0;
    immutable uint pc = points.length > MAX_POINT_LIGHTS ? MAX_POINT_LIGHTS : cast(uint) points.length;
    foreach (i; 0 .. pc) {
        if (!points[i].castShadows) continue;
        if (pUsed >= MAX_POINT_SHADOW_CASTERS) break;
        if (!s.hasOwnedPointShadow[pUsed]) {
            immutable farP = points[i].range > LIGHT_SHADOW_NEAR ? points[i].range : 25.0f;
            s.ownedPointShadows[pUsed] = PointShadowMap.createForDevice(
                s.device, POINT_SHADOW_RESOLUTION, LIGHT_SHADOW_NEAR, farP);
            s.hasOwnedPointShadow[pUsed] = true;
        } else if (points[i].range > LIGHT_SHADOW_NEAR) {
            s.ownedPointShadows[pUsed].farPlane = points[i].range;
        }
        pointPtrs[pUsed] = &s.ownedPointShadows[pUsed];
        pUsed++;
    }

    SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotPtrs;
    uint sUsed = 0;
    immutable uint sc = spots.length > MAX_SPOT_LIGHTS ? MAX_SPOT_LIGHTS : cast(uint) spots.length;
    foreach (i; 0 .. sc) {
        if (!spots[i].castShadows) continue;
        if (sUsed >= MAX_SPOT_SHADOW_CASTERS) break;
        if (!s.hasOwnedSpotShadow[sUsed]) {
            s.ownedSpotShadows[sUsed] = SpotShadowMap.createForDevice(s.device, SPOT_SHADOW_RESOLUTION);
            s.hasOwnedSpotShadow[sUsed] = true;
        }
        spotPtrs[sUsed] = &s.ownedSpotShadows[sUsed];
        sUsed++;
    }

    renderShadowsImpl(s, frame, dirLight, dirEnabled, shadowBias, points, spots,
        dirPtr, pointPtrs, spotPtrs, cascaded);
}

package(engine.scene) Mat4 resolvedSpotVP(ref const GpuSpotLight sl) {
    if (!sl.castShadows || sl.viewProj.m != Mat4.init.m)
        return sl.viewProj;
    immutable farP = sl.range > LIGHT_SHADOW_NEAR ? sl.range : 25.0f;
    return spotLightVPFromCone(sl.position, sl.direction, sl.outerConeDeg, LIGHT_SHADOW_NEAR, farP);
}

package(engine.scene) LightSet resolveLightsForShadows(ref const LightSet lights) {
    LightSet resolved = lights;
    immutable sc = resolved.spotCount < resolved.spots.length
        ? resolved.spotCount : cast(uint) resolved.spots.length;
    foreach (i; 0 .. sc) {
        resolved.spots[i].viewProj = resolvedSpotVP(resolved.spots[i]);
    }
    return resolved;
}

package(engine.scene) void renderShadowsImpl(ref Scene3DState s, ref FrameContext frame,
                   ref const GpuDirLight dirLight,
                   bool dirEnabled,
                   float shadowBias,
                   scope const(GpuPointLight)[] points,
                   scope const(GpuSpotLight)[] spots,
                   scope ShadowMap* dirShadow,
                   scope PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointShadows,
                   scope SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotShadows,
                   bool cascaded) @trusted {
    if (!frame.valid || frame.postResolved) return;
    auto zShadows = profileZone!"scene.shadows"();
    auto zLights = profileZone!"scene.shadows.lights"();

    s.cascadesPending = cascaded && dirShadow !is null;
    setLightsSlices(s, dirLight, dirEnabled, shadowBias, points, spots, dirShadow, pointShadows, spotShadows);
    bool fixedSpotVp = false;
    foreach (i; 0 .. s.frameData.spotCount) {
        if (!spots[i].castShadows) continue;
        immutable vp = resolvedSpotVP(spots[i]);
        if (vp.m != s.spotLightsStaging[i].viewProj) {
            s.spotLightsStaging[i].viewProj = vp.m;
            fixedSpotVp = true;
        }
    }
    if (fixedSpotVp && s.frameData.spotCount > 0) {
        updateBuffer(s.queue, s.spotLightsBuf, s.spotLightsStaging[]);
    }
    updateBuffer(s.queue, s.frameUniformBuf, (&s.frameData)[0 .. 1]);
    immutable uint cascadeCount = s.cascadesPending ? s.cascadeSet.count : 0;

    bool anyCast = (dirEnabled && dirLight.castShadows && dirShadow !is null);
    if (!anyCast) {
        foreach (i; 0 .. s.frameData.pointCount) {
            if (s.pointLightsStaging[i].shadowSlot >= 0) { anyCast = true; break; }
        }
    }
    if (!anyCast) {
        foreach (i; 0 .. s.frameData.spotCount) {
            if (s.spotLightsStaging[i].shadowSlot >= 0) { anyCast = true; break; }
        }
    }
    if (!anyCast) return;
    zLights.close();
    auto zPrepare = profileZone!"scene.shadows.prepare"();

    ensureShadowResources(s);

    Frustum dirFrustum;
    immutable bool cullDir = dirEnabled && dirLight.castShadows && dirShadow !is null
        && cascadeCount == 0;
    if (cullDir)
        dirFrustum = Frustum.fromViewProj(dirLight.viewProj);
    uint casterBatches = 0;
    foreach (ref b; s.batches[0 .. s.batchCount]) {
        if (b.instances.length == 0 || !b.material.renderState.depthWrite) continue;
        prepareBatch(s, b, cullDir ? &dirFrustum : null);
        casterBatches++;
    }
    uploadPendingBatches(s);

    zPrepare.close();
    auto zUpload = profileZone!"scene.shadows.upload"();
    import core.stdc.string : memcpy;
    void storeVp(uint slot, ref const float[16] m) {
        memcpy(s.shadowVpStaging.ptr + slot * SHADOW_VP_STRIDE, m.ptr, 64);
    }

    uint maxSlotUsed = 0;
    if (cascadeCount > 0) {
        foreach (c; 0 .. cascadeCount) storeVp(c, s.cascadeSet.viewProj[c].m);
        maxSlotUsed = cascadeCount;
    } else if (dirEnabled && dirLight.castShadows && dirShadow !is null) {
        storeVp(0, dirLight.viewProj.m);
        maxSlotUsed = 1;
    }
    foreach (i; 0 .. s.frameData.pointCount) {
        immutable int slot = s.pointLightsStaging[i].shadowSlot;
        if (slot < 0 || slot >= cast(int) MAX_POINT_SHADOW_CASTERS || pointShadows[slot] is null) continue;
        immutable vps = pointLightFaceVPs(
            points[i].position,
            pointShadows[slot].nearPlane,
            pointShadows[slot].farPlane);
        foreach (face; 0 .. 6) {
            immutable uSlot = DIR_SLOTS + cast(uint) slot * 6 + face;
            storeVp(uSlot, vps[face].m);
            if (uSlot + 1 > maxSlotUsed) maxSlotUsed = uSlot + 1;
        }
    }
    foreach (i; 0 .. s.frameData.spotCount) {
        immutable int slot = s.spotLightsStaging[i].shadowSlot;
        if (slot < 0 || slot >= cast(int) MAX_SPOT_SHADOW_CASTERS || spotShadows[slot] is null) continue;
        immutable uSlot = DIR_SLOTS + MAX_POINT_SHADOW_CASTERS * 6 + cast(uint) slot;
        storeVp(uSlot, s.spotLightsStaging[i].viewProj);
        if (uSlot + 1 > maxSlotUsed) maxSlotUsed = uSlot + 1;
    }

    if (maxSlotUsed == 0) return;
    wgpuQueueWriteBuffer(s.queue, s.shadowVpBuf, 0, s.shadowVpStaging.ptr, maxSlotUsed * SHADOW_VP_STRIDE);
    ensureSkinPalettesUploaded(s);

    zUpload.close();
    auto zCasters = profileZone!"scene.shadows.casters"();
    s.localCulled[] = false;
    s.casterStaging.clear();
    if (casterBatches > 0) {
        s.casterRanges.resize(MAX_SHADOW_PASS_SLOTS * s.batchCount);
        if (cascadeCount > 0) {
            uint[MAX_CASCADES] slots;
            foreach (c; 0 .. cascadeCount) slots[c] = c;
            gatherLocalCasters(s, slots[0 .. cascadeCount], Vec3(0, 0, 0), 0,
                               s.cascadeReceiverCulling ? s.cascadeReceivers[0 .. cascadeCount] : null);
        }
        foreach (i; 0 .. s.frameData.pointCount) {
            immutable int slot = s.pointLightsStaging[i].shadowSlot;
            if (slot < 0 || slot >= cast(int) MAX_POINT_SHADOW_CASTERS || pointShadows[slot] is null) continue;
            uint[6] slots;
            foreach (face; 0 .. 6) slots[face] = DIR_SLOTS + cast(uint) slot * 6 + face;
            gatherLocalCasters(s, slots[], points[i].position, pointShadows[slot].farPlane);
        }
        foreach (i; 0 .. s.frameData.spotCount) {
            immutable int slot = s.spotLightsStaging[i].shadowSlot;
            if (slot < 0 || slot >= cast(int) MAX_SPOT_SHADOW_CASTERS || spotShadows[slot] is null) continue;
            uint[1] slots = [DIR_SLOTS + MAX_POINT_SHADOW_CASTERS * 6 + cast(uint) slot];
            gatherLocalCasters(s, slots[], spots[i].position, spots[i].range);
        }
        uploadCasterStaging(s);
    }

    zCasters.close();
    auto zEncode = profileZone!"scene.shadows.encode"();
    frame.suspendScenePass();
    scope(exit) frame.resumeScenePass();
    cullStaticGpu(s, frame.encoder, true, cascadeCount > 0 ? cascadeCount
        : (dirEnabled && dirLight.castShadows && dirShadow !is null ? 1 : 0), cascadeCount > 0);
    auto gShadows = gpuScope!"gpu.shadows"(frame.encoder);

    immutable bool anyGeometry = casterBatches > 0 || s.staticCount > 0;
    if (cascadeCount > 0) {
        auto g = gpuScope!"gpu.shadows.cascades"(frame.encoder);
        static foreach (c; 0 .. MAX_CASCADES) {{
            if (c < cascadeCount) {
                enum string idx = "0123456789"[c .. c + 1];
                auto zc = profileZone!("scene.shadows.encode.cascade" ~ idx)();
                auto gc = gpuScope!("gpu.shadows.cascades.c" ~ idx)(frame.encoder);
                encodeShadowView(s, frame.encoder, dirShadow.layerViews[c], c, anyGeometry,
                                 ShadowViewKind.cascade);
            }
        }}
    } else if (dirEnabled && dirLight.castShadows && dirShadow !is null) {
        auto g = gpuScope!"gpu.shadows.directional"(frame.encoder);
        encodeShadowView(s, frame.encoder, dirShadow.depthView, 0, anyGeometry, ShadowViewKind.fixedDir);
    }
    auto gPoints = gpuScope!"gpu.shadows.points"(frame.encoder);
    foreach (i; 0 .. s.frameData.pointCount) {
        immutable int slot = s.pointLightsStaging[i].shadowSlot;
        if (slot < 0 || slot >= cast(int) MAX_POINT_SHADOW_CASTERS || pointShadows[slot] is null) continue;
        foreach (face; 0 .. 6) {
            encodeShadowView(
                s, frame.encoder,
                pointShadows[slot].faceViews[face],
                DIR_SLOTS + cast(uint) slot * 6 + face,
                anyGeometry, ShadowViewKind.local);
        }
    }
    gPoints.close();
    auto gSpots = gpuScope!"gpu.shadows.spots"(frame.encoder);
    foreach (i; 0 .. s.frameData.spotCount) {
        immutable int slot = s.spotLightsStaging[i].shadowSlot;
        if (slot < 0 || slot >= cast(int) MAX_SPOT_SHADOW_CASTERS || spotShadows[slot] is null) continue;
        encodeShadowView(
            s, frame.encoder,
            spotShadows[slot].depthView,
            DIR_SLOTS + MAX_POINT_SHADOW_CASTERS * 6 + cast(uint) slot,
            anyGeometry, ShadowViewKind.local);
    }
}

package(engine.scene) WGPURenderPipeline displacedShadowPipeline(ref Scene3DState s, uint shaderId, uint vertexStride,
                                                               bool doubleSided, bool mask) nothrow @nogc @trusted {
    if (shaderId == 0 || shaderId > s.surfaceShaderCount) return null;
    auto custom = &s.surfaceShaders[shaderId - 1];
    if (custom.displace == DisplaceKind.none) return null;
    immutable tangent = vertexStride == 48;
    immutable idx = (tangent ? 2u : 0u) + (doubleSided ? 1u : 0u);
    auto slot = mask ? &custom.shadowMaskPipelines[idx] : &custom.shadowPipelines[idx];
    if (*slot is null) {
        immutable t0 = MonoTime.currTime;
        {
            auto zc = profileZone!"shadow.create.pipeline"();
            *slot = createSurfaceShadowPipeline(
                s.device, s.shadowPipe.surfacePipelineLayout, tangent ? custom.shaderModuleTangent : custom.shaderModule,
                tangent ? 48 : 32, doubleSided, mask);
        }
        notePipelineCreated(s, shadowKey(PipelineKind.shadowDisplaced, shaderId,
                                      tangent ? MeshLayout.stride48 : MeshLayout.stride32, doubleSided, mask), t0);
    }
    return *slot;
}

package(engine.scene) bool casterDoubleSided(ref const TexMesh mesh, ref const Material mat) nothrow @nogc {
    return drawsBackFaces(mat, mesh.closed);
}

package(engine.scene) WGPUBindGroup tableShadowBindGroup(ref Scene3DState s, ref StaticInstanceBuffer sib, ref const Material mat) nothrow @nogc @trusted {
    if (!s.batchShadowCasters || mat.renderState.alphaMask || !mat.surfaceSlot.valid) return null;
    immutable id = mat.surfaceShader;
    if (id == 0 || id > s.surfaceShaderCount || s.surfaceShaders[id - 1].shadowTableModules[0] is null) return null;
    return sib.gpuData.tableBindGroup(s.device, s.shadowPipe.tableBindGroupLayout, mat.surfaceSlot.chunk);
}

package(engine.scene) WGPURenderPipeline tableShadowPipeline(ref Scene3DState s, uint shaderId, uint vertexStride, bool doubleSided) nothrow @nogc @trusted {
    if (shaderId == 0 || shaderId > s.surfaceShaderCount) return null;
    auto custom = &s.surfaceShaders[shaderId - 1];
    immutable tangent = vertexStride == 48;
    auto mod = custom.shadowTableModules[tangent ? 1 : 0];
    if (mod is null || s.shadowPipe.tablePipelineLayout is null) return null;
    auto slot = &custom.shadowTablePipelines[(tangent ? 2u : 0u) + (doubleSided ? 1u : 0u)];
    if (*slot is null) {
        immutable t0 = MonoTime.currTime;
        {
            auto zc = profileZone!"shadow.create.pipeline"();
            *slot = createSurfaceShadowPipeline(s.device, s.shadowPipe.tablePipelineLayout, mod,
                tangent ? 48 : 32, doubleSided, false, true);
        }
        notePipelineCreated(s, shadowKey(PipelineKind.shadowTable, shaderId,
                                      tangent ? MeshLayout.stride48 : MeshLayout.stride32, doubleSided), t0);
    }
    return *slot;
}

package(engine.scene) bool bindShadowCaster(ref Scene3DState s, WGPURenderPassEncoder pass, uint vertexStride, ref Material mat, bool ds,
                                             uint dynOffset, ref bool groupZeroIsSurface) nothrow @nogc @trusted {
    bool masked = mat.renderState.alphaMask;
    auto p = displacedShadowPipeline(s, mat.surfaceShader, vertexStride, ds, masked);
    if (p !is null) {
        wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowSurfaceBg, 1, &dynOffset);
        wgpuRenderPassEncoderSetBindGroup(pass, 1, mat.bindGroup, 0, null);
        groupZeroIsSurface = true;
    } else {
        if (groupZeroIsSurface) {
            wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
            groupZeroIsSurface = false;
        }
        if (masked) {
            p = maskedShadowPipeline(s, vertexStride == 48 ? MeshLayout.stride48 : MeshLayout.stride32, ds);
            if (p !is null) wgpuRenderPassEncoderSetBindGroup(pass, 1, mat.bindGroup, 0, null);
        }
        if (p is null) {
            masked = false;
            p = s.shadowPipe.pipelineFor(vertexStride, ds);
        }
    }
    wgpuRenderPassEncoderSetPipeline(pass, p);
    return masked;
}

package(engine.scene) void encodeShadowView(ref Scene3DState s, WGPUCommandEncoder encoder, WGPUTextureView targetView,
                                            uint vpSlot, bool drawBatches, ShadowViewKind kind) nothrow @nogc @trusted {
    auto pass = beginShadowPassView(encoder, targetView, true);
    immutable uint draws0 = s.frameStats.shadowDrawCalls;
    immutable uint dyn0 = s.frameStats.shadowInstancesDrawn;
    immutable uint stat0 = s.frameStats.shadowStaticInstancesDrawn;
    scope (exit) if (kind == ShadowViewKind.cascade && vpSlot < MAX_CASCADES) {
        s.frameStats.cascadeDrawCalls[vpSlot] += s.frameStats.shadowDrawCalls - draws0;
        s.frameStats.cascadeDynamicInstances[vpSlot] += s.frameStats.shadowInstancesDrawn - dyn0;
        s.frameStats.cascadeStaticInstances[vpSlot] += s.frameStats.shadowStaticInstancesDrawn - stat0;
    }
    immutable bool dirView = kind == ShadowViewKind.fixedDir;
    immutable bool distanceCull = kind != ShadowViewKind.local;
    immutable uint dynOffset = vpSlot * SHADOW_VP_STRIDE;
    Mat4 lightVp;
    {
        import core.stdc.string : memcpy;
        memcpy(lightVp.m.ptr, s.shadowVpStaging.ptr + vpSlot * SHADOW_VP_STRIDE, 64);
    }
    immutable lightFrustum = Frustum.fromViewProj(lightVp);
    if (drawBatches) {
        wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
        bool groupZeroIsSurface = false;
        foreach (bi, ref b; s.batches[0 .. s.batchCount]) {
            if (b.instances.length == 0 || !b.material.renderState.depthWrite) continue;
            uint first = b.base, count = cast(uint) b.instances.length;
            WGPUBuffer instBuf = s.sharedInstBuf;
            ulong instBytes = s.sharedCapacity * TexInstanceData.sizeof;
            if (dirView) {
                first = b.base + b.dirFirst;
                count = b.dirCount;
            } else if (s.localCulled[vpSlot]) {
                immutable r = s.casterRanges[vpSlot * s.batchCount + bi];
                if (!r.all) {
                    first = r.first;
                    count = r.count;
                    instBuf = s.casterBuf;
                    instBytes = s.casterStaging.length * TexInstanceData.sizeof;
                }
            }
            if (count == 0) continue;
            if (b.skinnedMesh !is null) {
                if (groupZeroIsSurface) {
                    wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
                    groupZeroIsSurface = false;
                }
                immutable ds = b.material.renderState.doubleSided;
                WGPURenderPipeline p;
                if (b.material.renderState.alphaMask) {
                    p = maskedShadowPipeline(s, MeshLayout.skinned, ds);
                    if (p !is null) wgpuRenderPassEncoderSetBindGroup(pass, 2, b.material.bindGroup, 0, null);
                }
                if (p is null) p = s.shadowPipe.skinnedPipelineFor(ds);
                wgpuRenderPassEncoderSetPipeline(pass, p);
                wgpuRenderPassEncoderSetBindGroup(pass, 1, s.skinPaletteBg, 0, null);
                wgpuRenderPassEncoderSetVertexBuffer(pass, 0, b.skinnedMesh.vertexBuffer, 0, b.skinnedMesh.vertexBufSize);
                wgpuRenderPassEncoderSetVertexBuffer(pass, 1, instBuf, 0, instBytes);
                wgpuRenderPassEncoderSetIndexBuffer(pass, b.skinnedMesh.indexBuffer, b.skinnedMesh.indexFormat, 0, b.skinnedMesh.indexBufSize);
                wgpuRenderPassEncoderDrawIndexed(pass, b.skinnedMesh.indexCount, count, 0, 0, first);
                s.frameStats.shadowDrawCalls++;
                s.frameStats.shadowInstancesDrawn += count;
                continue;
            }
            immutable masked = bindShadowCaster(s, pass, b.mesh.vertexStride, *b.material,
                                                casterDoubleSided(*b.mesh, *b.material), dynOffset,
                                                groupZeroIsSurface);
            wgpuRenderPassEncoderSetVertexBuffer(pass, 0, b.mesh.vertexBuffer, 0, b.mesh.vertexBufSize);
            wgpuRenderPassEncoderSetVertexBuffer(pass, 1, instBuf, 0, instBytes);
            ShadowLodDraw lod = b.mesh.shadowLodDraw(b.lod, masked);
            WGPUBuffer indexBuf = lod.useLodRange ? b.mesh.indexBuffer : b.mesh.shadowDrawBuffer();
            ulong indexBytes = lod.useLodRange ? b.mesh.indexBufSize : b.mesh.shadowDrawBytes();
            wgpuRenderPassEncoderSetIndexBuffer(pass, indexBuf, b.mesh.indexFormat, 0, indexBytes);
            wgpuRenderPassEncoderDrawIndexed(pass, lod.count, count, lod.first, 0, first);
            s.frameStats.shadowDrawCalls++;
            s.frameStats.shadowInstancesDrawn += count;
        }
        if (groupZeroIsSurface) {
            wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
            groupZeroIsSurface = false;
        }
        if (s.staticCount > 0) {
            foreach (sib; s.staticBufs[0 .. s.staticCount])
                if (sib.gpuCulled && kind != ShadowViewKind.local)
                    encodeStaticShadowGpu(s, pass, *sib, 1 + vpSlot, dynOffset);
                else encodeStaticShadow(s, pass, *sib, lightFrustum, distanceCull, dynOffset,
                    kind == ShadowViewKind.cascade && s.cascadeReceiverCulling && vpSlot < MAX_CASCADES
                        ? &s.cascadeReceivers[vpSlot] : null);
        }
    }
    if (kind != ShadowViewKind.local) {
        foreach (hook; s.shadowHooks[0 .. s.shadowHookCount])
            hook(pass, s.shadowVpBg, dynOffset, lightFrustum);
    }
    endShadowPass(pass);
}

package(engine.scene) void encodeStaticShadow(ref Scene3DState s, WGPURenderPassEncoder pass, ref StaticInstanceBuffer sib,
                                              ref const Frustum lightFrustum, bool dirView,
                                              uint dynOffset, const(ReceiverCull)* receiver = null) nothrow @nogc @trusted {
    immutable n = collectStaticRuns(s, sib, lightFrustum, dirView, receiver);
    bool groupZeroIsSurface = false;
    scope(exit) if (groupZeroIsSurface)
        wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
    uint boundGroup = uint.max;
    WGPUBuffer boundIndex = null;
    bool instancesBound = false;
    bool masked = false;
    foreach (ref run; s.staticRuns[0 .. n]) {
        auto g = &sib.groups[run.group];
        auto mesh = sib.meshes[g.mesh];
        auto mat = sib.materials[g.material];
        if (!mat.renderState.depthWrite) continue;
        if (run.group == boundGroup) {
            ShadowLodDraw lodSame = mesh.shadowLodDraw(run.lod, masked);
            WGPUBuffer ib = lodSame.useLodRange ? mesh.indexBuffer : mesh.shadowDrawBuffer();
            if (ib !is boundIndex) {
                wgpuRenderPassEncoderSetIndexBuffer(pass, ib, mesh.indexFormat, 0,
                    lodSame.useLodRange ? mesh.indexBufSize : mesh.shadowDrawBytes());
                boundIndex = ib;
            }
            wgpuRenderPassEncoderDrawIndexed(pass, lodSame.count, run.count, lodSame.first, 0, run.firstInstance);
            s.frameStats.shadowDrawCalls++;
            s.frameStats.shadowStaticInstancesDrawn += run.count;
            continue;
        }
        boundGroup = run.group;
        masked = bindShadowCaster(s, pass, mesh.vertexStride, *mat, casterDoubleSided(*mesh, *mat), dynOffset,
                                  groupZeroIsSurface);
        wgpuRenderPassEncoderSetVertexBuffer(pass, 0, mesh.vertexBuffer, 0, mesh.vertexBufSize);
        if (!instancesBound) {
            wgpuRenderPassEncoderSetVertexBuffer(
                pass, 1, sib.instanceBuf, 0, sib.instanceCount * TexInstanceData.sizeof);
            instancesBound = true;
        }
        ShadowLodDraw lod = mesh.shadowLodDraw(run.lod, masked);
        WGPUBuffer indexBuf = lod.useLodRange ? mesh.indexBuffer : mesh.shadowDrawBuffer();
        ulong indexBytes = lod.useLodRange ? mesh.indexBufSize : mesh.shadowDrawBytes();
        wgpuRenderPassEncoderSetIndexBuffer(pass, indexBuf, mesh.indexFormat, 0, indexBytes);
        boundIndex = indexBuf;
        wgpuRenderPassEncoderDrawIndexed(pass, lod.count, run.count, lod.first, 0, run.firstInstance);
        s.frameStats.shadowDrawCalls++;
        s.frameStats.shadowStaticInstancesDrawn += run.count;
    }
}

package(engine.scene) void encodeStaticShadowGpu(ref Scene3DState s, WGPURenderPassEncoder pass, ref StaticInstanceBuffer sib,
                                                 uint view, uint dynOffset) nothrow @nogc @trusted {
    auto d = &sib.gpuData;
    bool groupZeroIsSurface = false;
    scope(exit) if (groupZeroIsSurface)
        wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowVpBg, 1, &dynOffset);
    wgpuRenderPassEncoderSetVertexBuffer(pass, 1, d.views[view].visible, 0,
        sib.instanceCount * TexInstanceData.sizeof);
    uint boundStride = uint.max, boundFormat = uint.max;
    size_t i = 0;
    while (i < d.order.length) {
        immutable gi = d.order[i];
        auto mesh = sib.meshes[sib.groups[d.partGroup[gi]].mesh];
        auto mat = sib.materials[sib.groups[d.partGroup[gi]].material];
        if (!mat.renderState.depthWrite) { i++; continue; }
        immutable ds = casterDoubleSided(*mesh, *mat);
        immutable plain = !mat.renderState.alphaMask && mat.surfaceShader == 0;
        auto tableBg = plain ? null : tableShadowBindGroup(s, sib, *mat);
        auto tablePipe = tableBg is null ? null : tableShadowPipeline(s, mat.surfaceShader, mesh.vertexStride, ds);
        immutable table = tablePipe !is null;
        immutable first = d.groups[gi].firstArg;
        uint count = 0;
        for (; i < d.order.length; i++) {
            immutable gj = d.order[i];
            auto mj = sib.meshes[sib.groups[d.partGroup[gj]].mesh];
            auto tj = sib.materials[sib.groups[d.partGroup[gj]].material];
            if (mj.vertexStride != mesh.vertexStride || mj.indexFormat != mesh.indexFormat
                    || !tj.renderState.depthWrite || casterDoubleSided(*mj, *tj) != ds)
                break;
            if (table) {
                if (tj.surfaceShader != mat.surfaceShader || tj.renderState.alphaMask
                        || tj.surfaceSlot.chunk != mat.surfaceSlot.chunk)
                    break;
            } else if (plain ? (tj.renderState.alphaMask || tj.surfaceShader != 0) : tj !is mat) {
                break;
            }
            count += d.groups[gj].lodLevels > 1 ? d.groups[gj].lodLevels : 1;
        }
        if (table) {
            wgpuRenderPassEncoderSetBindGroup(pass, 0, s.shadowSurfaceBg, 1, &dynOffset);
            wgpuRenderPassEncoderSetBindGroup(pass, 1, tableBg, 0, null);
            wgpuRenderPassEncoderSetPipeline(pass, tablePipe);
            groupZeroIsSurface = true;
        } else {
            bindShadowCaster(s, pass, mesh.vertexStride, *mat, ds, dynOffset, groupZeroIsSurface);
        }
        immutable si = MeshPool.strideIndex(mesh.vertexStride), fi = MeshPool.formatIndex(mesh.indexFormat);
        if (si != boundStride) {
            wgpuRenderPassEncoderSetVertexBuffer(pass, 0, d.pool.vertices[si], 0, d.pool.vertexBytes[si]);
            boundStride = si;
        }
        if (fi != boundFormat) {
            wgpuRenderPassEncoderSetIndexBuffer(pass, d.pool.indices[fi], mesh.indexFormat, 0, d.pool.indexBytes[fi]);
            boundFormat = fi;
        }
        wgpuRenderPassEncoderMultiDrawIndexedIndirect(pass, d.views[view].args,
            first * cast(ulong) INDIRECT_STRIDE, count);
        s.frameStats.shadowDrawCalls++;
    }
}
