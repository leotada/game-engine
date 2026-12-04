/// Initialization, teardown, default placeholders, and frame bind group construction.
module engine.scene.textured.lifecycle;

import bindings.wgpu;
import engine.core.log : fatal;
import engine.gpu.buffer : createStorageBuffer, createUniformBuffer, destroyBuffer, updateBuffer;
import engine.gpu.clustered : ClusteredLightCuller, DECAL_RECORD_SIZE;
import engine.gpu.context : GpuContext;
import engine.gpu.ibl : IblEnvironment;
import engine.gpu.pipeline : createTexturedPipeline3D, DECAL_RANGE_BYTES, FRAME_BINDING_COUNT, FRAME_UNIFORMS_SIZE;
import engine.gpu.renderer : Renderer;
import engine.math.mat : Mat4;
import engine.scene.light : MAX_POINT_SHADOW_CASTERS, MAX_SPOT_SHADOW_CASTERS;
import engine.scene.textured.batching : rebuildSkinPaletteBindGroup, releaseBatches, reserveBatches;
import engine.scene.textured.state;
import engine.scene.textured.types;
import engine.water.gpu_data : GpuWaterData, WATER_DATA_SIZE;

@safe:

package(engine.scene) void createSceneState(ref Scene3DState s, ref GpuContext gpu,
                                            uint maxBatches = DEFAULT_MAX_BATCHES,
                                            bool createIbl = true) @trusted {
    if (maxBatches == 0) maxBatches = DEFAULT_MAX_BATCHES;
    s.device = gpu.getDevice();
    s.queue = gpu.getQueue();
    auto device = s.device;

    s.pipeline = createTexturedPipeline3D(device, Renderer.sceneFormat());
    s.frameUniformBuf = createUniformBuffer(device, FRAME_UNIFORMS_SIZE);
    s.pointLightBufCap = INITIAL_POINT_LIGHT_CAP;
    s.spotLightBufCap = INITIAL_SPOT_LIGHT_CAP;
    s.pointLightsBuf = createStorageBuffer(device, s.pointLightBufCap * GpuPointLightUbo.sizeof);
    s.spotLightsBuf = createStorageBuffer(device, s.spotLightBufCap * GpuSpotLightUbo.sizeof);
    s.pointLightsStaging.reserve(INITIAL_POINT_LIGHT_CAP);
    s.spotLightsStaging.reserve(INITIAL_SPOT_LIGHT_CAP);
    {
        GpuPointLightUbo[1] zeroP;
        updateBuffer(s.queue, s.pointLightsBuf, zeroP[]);
        GpuSpotLightUbo[1] zeroS;
        updateBuffer(s.queue, s.spotLightsBuf, zeroS[]);
    }
    s.waterDataBuf = createStorageBuffer(device, WATER_DATA_SIZE);
    GpuWaterData noWater;
    updateBuffer(s.queue, s.waterDataBuf, &noWater, WATER_DATA_SIZE);
    s.clusterCuller = ClusteredLightCuller.create(device, s.queue);
    createDefaultDecals(s, device);

    s.frameData = FrameUniforms.init;
    s.frameData.viewProj = Mat4.identity().m;
    s.frameData.dirEnabled = 1;
    s.frameData.dirLight.intensity = 3.5f;
    s.frameData.dirLight.color = [1.0f, 0.98f, 0.92f];
    s.frameData.dirLight.direction = [0.3f, 1.0f, 0.5f];
    s.frameData.dirLight.viewProj = Mat4.identity().m;
    s.frameData.shadowBias = 0.0004f;
    s.frameData.iblIntensity = 1.0f;

    s.frameData.invViewProj = Mat4.identity().m;
    foreach (ref m; s.frameData.cascadeViewProj) m = Mat4.identity().m;

    createDefaultShadows(s, device);
    rebuildFrameBindGroup(
        s,
        s.defaultShadowSampler,
        s.defaultShadowArrayView,
        s.defaultShadowCubeView, s.defaultShadowCubeView,
        s.defaultShadowCubeView, s.defaultShadowCubeView,
        s.defaultShadow2dView, s.defaultShadow2dView,
        s.defaultSceneColorView, s.defaultShadow2dView);

    s.ownedIbl = createIbl
        ? IblEnvironment.create(gpu, s.pipeline.iblBindGroupLayout)
        : IblEnvironment.createSolid(gpu, s.pipeline.iblBindGroupLayout, [0.25f, 0.25f, 0.25f], [0.25f, 0.25f, 0.25f]);
    s.iblBindGroup = s.ownedIbl.bindGroup;
    s.ownsIbl = true;

    reserveBatches(s, maxBatches < MAX_BATCHES_HARD ? maxBatches : MAX_BATCHES_HARD);
    s.skinPaletteCapacity = INITIAL_SKIN_PALETTE_MATRICES;
    s.skinPaletteBuf = createStorageBuffer(device, s.skinPaletteCapacity * Mat4.sizeof);
    rebuildSkinPaletteBindGroup(s);
}

package(engine.scene) void destroySceneState(ref Scene3DState s) nothrow @nogc @trusted {
    foreach (ref v; s.variants[0 .. s.variantCount]) {
        if (v.pipeline !is null) wgpuRenderPipelineRelease(v.pipeline);
        if (v.pipelineTangent !is null) wgpuRenderPipelineRelease(v.pipelineTangent);
        if (v.pipelineSkinned !is null) wgpuRenderPipelineRelease(v.pipelineSkinned);
    }
    s.variantCount = 0;
    if (s.skinPaletteBg !is null) { wgpuBindGroupRelease(s.skinPaletteBg); s.skinPaletteBg = null; }
    destroyBuffer(s.skinPaletteBuf); s.skinPaletteBuf = null;
    s.skinPaletteCapacity = 0;
    s.skinPaletteStaging.release();
    foreach (ref sh; s.surfaceShaders[0 .. s.surfaceShaderCount]) sh.release();
    foreach (ref c; s.coloredShaders) c.release();
    s.surfaceShaderCount = 0;
    releaseBatches(s);
    s.partitionScratch.release();
    s.partitionClasses.release();
    s.staticRuns.release();
    s.staticCellVisible.release();
    destroyBuffer(s.casterBuf);
    s.casterBuf = null;
    destroyBuffer(s.sharedInstBuf);
    s.sharedInstBuf = null;
    s.sharedCapacity = 0;
    s.sharedStaging.release();
    s.casterCapacity = 0;
    s.casterStaging.release();
    s.casterRanges.release();
    s.casterCandidates.release();
    s.casterSpheres.release();
    if (s.frameBindGroup !is null) {
        wgpuBindGroupRelease(s.frameBindGroup);
        s.frameBindGroup = null;
    }
    destroyBuffer(s.frameUniformBuf);
    destroyBuffer(s.pointLightsBuf);
    s.pointLightsBuf = null;
    destroyBuffer(s.spotLightsBuf);
    s.spotLightsBuf = null;
    s.pointLightsStaging.release();
    s.spotLightsStaging.release();
    s.clusterCuller.destroy();
    if (s.defaultDecalView !is null) { wgpuTextureViewRelease(s.defaultDecalView); s.defaultDecalView = null; }
    if (s.defaultDecalTex !is null) { wgpuTextureRelease(s.defaultDecalTex); s.defaultDecalTex = null; }
    if (s.defaultDecalSampler !is null) { wgpuSamplerRelease(s.defaultDecalSampler); s.defaultDecalSampler = null; }
    destroyBuffer(s.defaultDecalBuf);
    s.defaultDecalBuf = null;
    s.staticCuller.destroy();
    destroyBuffer(s.waterDataBuf);
    s.waterDataBuf = null;
    if (s.ownsIbl) s.ownedIbl.destroy();
    if (s.defaultShadowSampler !is null) {
        wgpuSamplerRelease(s.defaultShadowSampler);
        s.defaultShadowSampler = null;
    }
    if (s.defaultShadow2dView !is null) {
        wgpuTextureViewRelease(s.defaultShadow2dView);
        s.defaultShadow2dView = null;
    }
    if (s.defaultShadowArrayView !is null) {
        wgpuTextureViewRelease(s.defaultShadowArrayView);
        s.defaultShadowArrayView = null;
    }
    if (s.defaultShadow2dTex !is null) {
        wgpuTextureRelease(s.defaultShadow2dTex);
        s.defaultShadow2dTex = null;
    }
    if (s.defaultShadowCubeView !is null) {
        wgpuTextureViewRelease(s.defaultShadowCubeView);
        s.defaultShadowCubeView = null;
    }
    if (s.defaultShadowCubeTex !is null) {
        wgpuTextureRelease(s.defaultShadowCubeTex);
        s.defaultShadowCubeTex = null;
    }
    if (s.defaultSceneColorView !is null) {
        wgpuTextureViewRelease(s.defaultSceneColorView);
        s.defaultSceneColorView = null;
    }
    if (s.defaultSceneColorTex !is null) {
        wgpuTextureRelease(s.defaultSceneColorTex);
        s.defaultSceneColorTex = null;
    }
    if (s.hasOwnedDirShadow) { s.ownedDirShadow.destroy(); s.hasOwnedDirShadow = false; }
    foreach (i; 0 .. MAX_POINT_SHADOW_CASTERS) {
        if (s.hasOwnedPointShadow[i]) { s.ownedPointShadows[i].destroy(); s.hasOwnedPointShadow[i] = false; }
    }
    foreach (i; 0 .. MAX_SPOT_SHADOW_CASTERS) {
        if (s.hasOwnedSpotShadow[i]) { s.ownedSpotShadows[i].destroy(); s.hasOwnedSpotShadow[i] = false; }
    }
    s.sky.destroy();
    s.skyEnabled = false;
    if (s.shadowVpBg !is null) { wgpuBindGroupRelease(s.shadowVpBg); s.shadowVpBg = null; }
    if (s.shadowSurfaceBg !is null) { wgpuBindGroupRelease(s.shadowSurfaceBg); s.shadowSurfaceBg = null; }
    destroyBuffer(s.shadowVpBuf); s.shadowVpBuf = null;
    if (s.shadowPipeReady) { s.shadowPipe.release(); s.shadowPipeReady = false; }
    s.pipeline.release();
}

package(engine.scene) void createDefaultShadows(ref Scene3DState s, WGPUDevice device) @trusted {
    {
        WGPUTextureDescriptor td;
        td.usage = WGPUTextureUsage.renderAttachment | WGPUTextureUsage.textureBinding;
        td.dimension = WGPUTextureDimension.dim2D;
        td.size = WGPUExtent3D(1, 1, 1);
        td.format = WGPUTextureFormat.depth32Float;
        s.defaultShadow2dTex = wgpuDeviceCreateTexture(device, &td);

        WGPUTextureViewDescriptor vd;
        vd.format = WGPUTextureFormat.depth32Float;
        vd.dimension = WGPUTextureViewDimension.dim2D;
        vd.aspect = WGPUTextureAspect.depthOnly;
        s.defaultShadow2dView = wgpuTextureCreateView(s.defaultShadow2dTex, &vd);

        WGPUTextureViewDescriptor avd;
        avd.format = WGPUTextureFormat.depth32Float;
        avd.dimension = WGPUTextureViewDimension.dim2DArray;
        avd.aspect = WGPUTextureAspect.depthOnly;
        avd.baseArrayLayer = 0;
        avd.arrayLayerCount = 1;
        s.defaultShadowArrayView = wgpuTextureCreateView(s.defaultShadow2dTex, &avd);
    }
    {
        WGPUTextureDescriptor td;
        td.usage = WGPUTextureUsage.renderAttachment | WGPUTextureUsage.textureBinding;
        td.dimension = WGPUTextureDimension.dim2D;
        td.size = WGPUExtent3D(1, 1, 6);
        td.format = WGPUTextureFormat.depth32Float;
        s.defaultShadowCubeTex = wgpuDeviceCreateTexture(device, &td);

        WGPUTextureViewDescriptor vd;
        vd.format = WGPUTextureFormat.depth32Float;
        vd.dimension = WGPUTextureViewDimension.cube;
        vd.aspect = WGPUTextureAspect.depthOnly;
        vd.baseArrayLayer = 0;
        vd.arrayLayerCount = 6;
        s.defaultShadowCubeView = wgpuTextureCreateView(s.defaultShadowCubeTex, &vd);
    }

    WGPUSamplerDescriptor sd;
    sd.addressModeU = WGPUAddressMode.clampToEdge;
    sd.addressModeV = WGPUAddressMode.clampToEdge;
    sd.addressModeW = WGPUAddressMode.clampToEdge;
    sd.magFilter = WGPUFilterMode.linear;
    sd.minFilter = WGPUFilterMode.linear;
    sd.mipmapFilter = WGPUMipmapFilterMode.nearest;
    sd.compare = WGPUCompareFunction.lessEqual;
    sd.maxAnisotropy = 1;
    s.defaultShadowSampler = wgpuDeviceCreateSampler(device, &sd);

    clearDepthView(s, device, s.defaultShadow2dView);
    foreach (face; 0 .. 6) {
        WGPUTextureViewDescriptor faceVd;
        faceVd.format = WGPUTextureFormat.depth32Float;
        faceVd.dimension = WGPUTextureViewDimension.dim2D;
        faceVd.aspect = WGPUTextureAspect.depthOnly;
        faceVd.baseArrayLayer = face;
        faceVd.arrayLayerCount = 1;
        auto faceView = wgpuTextureCreateView(s.defaultShadowCubeTex, &faceVd);
        clearDepthView(s, device, faceView);
        wgpuTextureViewRelease(faceView);
    }

    {
        WGPUTextureDescriptor td;
        td.usage = WGPUTextureUsage.textureBinding | WGPUTextureUsage.copyDst;
        td.dimension = WGPUTextureDimension.dim2D;
        td.size = WGPUExtent3D(1, 1, 1);
        td.format = Renderer.sceneFormat();
        s.defaultSceneColorTex = wgpuDeviceCreateTexture(device, &td);

        WGPUImageCopyTexture dst;
        dst.texture = s.defaultSceneColorTex;
        WGPUTextureDataLayout layout;
        layout.bytesPerRow = 8;
        layout.rowsPerImage = 1;
        WGPUExtent3D extent = WGPUExtent3D(1, 1, 1);
        immutable ubyte[8] zeroColor = 0;
        wgpuQueueWriteTexture(s.queue, &dst, zeroColor.ptr, zeroColor.sizeof, &layout, &extent);

        WGPUTextureViewDescriptor vd;
        vd.format = Renderer.sceneFormat();
        vd.dimension = WGPUTextureViewDimension.dim2D;
        s.defaultSceneColorView = wgpuTextureCreateView(s.defaultSceneColorTex, &vd);
    }
}

package(engine.scene) void clearDepthView(ref Scene3DState s, WGPUDevice device, WGPUTextureView view) @trusted {
    WGPUCommandEncoderDescriptor encDesc;
    auto enc = wgpuDeviceCreateCommandEncoder(device, &encDesc);
    WGPURenderPassDepthStencilAttachment depthAtt;
    depthAtt.view = view;
    depthAtt.depthLoadOp = WGPULoadOp.clear;
    depthAtt.depthStoreOp = WGPUStoreOp.store;
    depthAtt.depthClearValue = 1.0f;
    WGPURenderPassDescriptor pd;
    pd.depthStencilAttachment = &depthAtt;
    auto pass = wgpuCommandEncoderBeginRenderPass(enc, &pd);
    wgpuRenderPassEncoderEnd(pass);
    wgpuRenderPassEncoderRelease(pass);
    WGPUCommandBufferDescriptor cbDesc;
    auto cmd = wgpuCommandEncoderFinish(enc, &cbDesc);
    wgpuCommandEncoderRelease(enc);
    wgpuQueueSubmit(s.queue, 1, &cmd);
    wgpuCommandBufferRelease(cmd);
}

package(engine.scene) void createDefaultDecals(ref Scene3DState s, WGPUDevice dev) @trusted {
    s.defaultDecalBuf = createStorageBuffer(dev, DECAL_RECORD_SIZE);
    WGPUTextureDescriptor td;
    td.usage = WGPUTextureUsage.textureBinding;
    td.dimension = WGPUTextureDimension.dim2D;
    td.size = WGPUExtent3D(1, 1, 1);
    td.format = WGPUTextureFormat.rgba8Unorm;
    s.defaultDecalTex = wgpuDeviceCreateTexture(dev, &td);
    WGPUTextureViewDescriptor vd;
    vd.format = td.format;
    vd.dimension = WGPUTextureViewDimension.dim2DArray;
    s.defaultDecalView = wgpuTextureCreateView(s.defaultDecalTex, &vd);
    WGPUSamplerDescriptor sd;
    s.defaultDecalSampler = wgpuDeviceCreateSampler(dev, &sd);
    s.decalBuf = s.defaultDecalBuf;
    s.decalBufBytes = DECAL_RECORD_SIZE;
    s.decalRangeBuf = s.defaultDecalBuf;
    s.decalRangeBytes = DECAL_RANGE_BYTES;
    s.decalAlbedoView = s.decalNormalView = s.decalOrmView = s.defaultDecalView;
    s.decalSampler = s.defaultDecalSampler;
}

package(engine.scene) void setDecalResources(ref Scene3DState s, WGPUBuffer records, ulong bytes, WGPUBuffer ranges, ulong rangeBytes,
                                            WGPUTextureView albedo, WGPUTextureView normal, WGPUTextureView orm,
                                            WGPUSampler sampler, bool parallax = false) nothrow @nogc {
    s.decalsAttached = records !is null;
    s.decalParallax = s.decalsAttached && parallax;
    s.decalBuf = s.decalsAttached ? records : s.defaultDecalBuf;
    s.decalBufBytes = s.decalsAttached ? bytes : DECAL_RECORD_SIZE;
    s.decalRangeBuf = s.decalsAttached ? ranges : s.defaultDecalBuf;
    s.decalRangeBytes = s.decalsAttached ? rangeBytes : DECAL_RANGE_BYTES;
    s.decalAlbedoView = s.decalsAttached ? albedo : s.defaultDecalView;
    s.decalNormalView = s.decalsAttached ? normal : s.defaultDecalView;
    s.decalOrmView = s.decalsAttached ? orm : s.defaultDecalView;
    s.decalSampler = s.decalsAttached ? sampler : s.defaultDecalSampler;
    s.decalCount = 0;
    s.lightBufGen++;
}

package(engine.scene) void rebuildFrameBindGroup(
    ref Scene3DState s,
    WGPUSampler shadowSampler,
    WGPUTextureView dirView,
    WGPUTextureView point0, WGPUTextureView point1,
    WGPUTextureView point2, WGPUTextureView point3,
    WGPUTextureView spot0, WGPUTextureView spot1,
    WGPUTextureView sceneColorView = null,
    WGPUTextureView sceneDepthView = null) @trusted
{
    WGPUTextureView[7] views = [dirView, point0, point1, point2, point3, spot0, spot1];
    WGPUTextureView resolvedSceneColor = sceneColorView !is null ? sceneColorView : s.defaultSceneColorView;
    WGPUTextureView resolvedSceneDepth = sceneDepthView !is null ? sceneDepthView : s.defaultShadow2dView;
    if (s.frameBindGroup !is null && shadowSampler is s.boundShadowSampler
        && views == s.boundShadowViews && resolvedSceneColor is s.boundSceneColorView
        && resolvedSceneDepth is s.boundSceneDepthView
        && s.lightBufGen == s.boundLightBufGen
        && s.pointLightsBuf is s.boundPointLightsBuf && s.spotLightsBuf is s.boundSpotLightsBuf)
        return;
    s.boundShadowSampler = shadowSampler;
    s.boundShadowViews = views;
    s.boundSceneColorView = resolvedSceneColor;
    s.boundSceneDepthView = resolvedSceneDepth;
    s.boundPointLightsBuf = s.pointLightsBuf;
    s.boundSpotLightsBuf = s.spotLightsBuf;
    s.boundLightBufGen = s.lightBufGen;
    if (s.frameBindGroup !is null) {
        wgpuBindGroupRelease(s.frameBindGroup);
        s.frameBindGroup = null;
    }
    WGPUBindGroupEntry[FRAME_BINDING_COUNT] entries;
    entries[0].binding = 0;
    entries[0].buffer = s.frameUniformBuf;
    entries[0].offset = 0;
    entries[0].size = FRAME_UNIFORMS_SIZE;
    entries[1].binding = 1;
    entries[1].sampler = shadowSampler;
    entries[2].binding = 2;
    entries[2].textureView = dirView;
    entries[3].binding = 3;
    entries[3].textureView = point0;
    entries[4].binding = 4;
    entries[4].textureView = point1;
    entries[5].binding = 5;
    entries[5].textureView = point2;
    entries[6].binding = 6;
    entries[6].textureView = point3;
    entries[7].binding = 7;
    entries[7].textureView = spot0;
    entries[8].binding = 8;
    entries[8].textureView = spot1;
    entries[9].binding = 9;
    entries[9].buffer = s.pointLightsBuf;
    entries[9].offset = 0;
    entries[9].size = s.pointLightBufCap * GpuPointLightUbo.sizeof;
    entries[10].binding = 10;
    entries[10].buffer = s.waterDataBuf;
    entries[10].offset = 0;
    entries[10].size = WATER_DATA_SIZE;
    entries[11].binding = 11;
    entries[11].textureView = resolvedSceneColor;
    entries[12].binding = 12;
    entries[12].textureView = resolvedSceneDepth;
    entries[13].binding = 13;
    entries[13].buffer = s.spotLightsBuf;
    entries[13].offset = 0;
    entries[13].size = s.spotLightBufCap * GpuSpotLightUbo.sizeof;
    entries[14].binding = 14;
    entries[14].buffer = s.clusterCuller.gridBuffer();
    entries[14].offset = 0;
    entries[14].size = ClusteredLightCuller.gridBufferSize();
    entries[15].binding = 15;
    entries[15].buffer = s.clusterCuller.indicesBuffer();
    entries[15].offset = 0;
    entries[15].size = ClusteredLightCuller.indicesBufferSize();
    entries[16].binding = 16;
    entries[16].buffer = s.decalBuf;
    entries[16].size = s.decalBufBytes;
    entries[17].binding = 17;
    entries[17].textureView = s.decalAlbedoView;
    entries[18].binding = 18;
    entries[18].textureView = s.decalNormalView;
    entries[19].binding = 19;
    entries[19].sampler = s.decalSampler;
    entries[20].binding = 20;
    entries[20].textureView = s.decalOrmView;
    entries[21].binding = 21;
    entries[21].buffer = s.decalRangeBuf;
    entries[21].size = s.decalRangeBytes;

    WGPUBindGroupDescriptor desc;
    desc.layout = s.pipeline.frameBindGroupLayout;
    desc.entryCount = FRAME_BINDING_COUNT;
    desc.entries = entries.ptr;
    s.frameBindGroup = wgpuDeviceCreateBindGroup(s.device, &desc);
    if (s.frameBindGroup is null) fatal("Failed to create frame bind group");
}

package(engine.scene) void setSceneSnapshotViews(ref Scene3DState s, WGPUTextureView sceneColorView, WGPUTextureView sceneDepthView) @trusted {
    rebuildFrameBindGroup(
        s,
        s.boundShadowSampler,
        s.boundShadowViews[0],
        s.boundShadowViews[1], s.boundShadowViews[2],
        s.boundShadowViews[3], s.boundShadowViews[4],
        s.boundShadowViews[5], s.boundShadowViews[6],
        sceneColorView !is null ? sceneColorView : s.defaultSceneColorView,
        sceneDepthView !is null ? sceneDepthView : s.defaultShadow2dView);
}
