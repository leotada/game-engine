/// Batch table management, shared instance uploads, and skin palette buffers.
module engine.scene.textured.batching;

import bindings.wgpu;
import engine.core.log : warn;
import engine.gpu.buffer : createDynamicVertexBuffer, createStorageBuffer, destroyBuffer;
import engine.gpu.context : GpuContext;
import engine.gpu.pipeline : TexInstanceData;
import engine.gpu.skinned : SkinnedMesh;
import engine.graphics.material : Material;
import engine.graphics.texmesh : TexMesh;
import engine.math.mat : Mat4;
import engine.scene.textured.state;
import engine.scene.textured.types;
import engine.devtools.profiler : profileZone;

@safe:

package(engine.scene) Batch* findOrAdd(ref Scene3DState s, ref TexMesh mesh, ref Material material, ubyte lod) nothrow @nogc @trusted {
    auto b = findOrAddKey(s, cast(size_t) &mesh, cast(size_t) &material, lod);
    if (b !is null && b.material is null) {
        b.mesh = &mesh;
        b.material = &material;
    }
    return b;
}

package(engine.scene) Batch* findOrAddSkinned(ref Scene3DState s, ref SkinnedMesh mesh, ref Material material) nothrow @nogc @trusted {
    auto b = findOrAddKey(s, cast(size_t) &mesh, cast(size_t) &material, SKINNED_BATCH_LOD);
    if (b !is null && b.material is null) {
        b.skinnedMesh = &mesh;
        b.material = &material;
    }
    return b;
}

package(engine.scene) Batch* findOrAddKey(ref Scene3DState s, size_t meshKey, size_t matKey, ubyte lod) nothrow @nogc {
    immutable found = s.batchMap.find(meshKey, matKey, lod);
    if (found != BatchMap.none) return &s.batches[found];
    if (s.batchCount >= s.batches.length) {
        if (s.batches.length >= MAX_BATCHES_HARD) {
            if (s.frameStats.droppedDraws == 0)
                warn("Scene3DTextured: batch table at its ", s.batches.length,
                     " (mesh, material, lod) ceiling; dropping draws this frame",
                     " (see RenderStats.droppedDraws)");
            s.frameStats.droppedDraws++;
            s.droppedDrawsTotal++;
            return null;
        }
        immutable size_t want = s.batches.length < 8 ? 16 : s.batches.length * 2;
        reserveBatches(s, want < MAX_BATCHES_HARD ? want : MAX_BATCHES_HARD);
        s.batchGrowths++;
    }
    auto b = &s.batches[s.batchCount];
    b.mesh = null;
    b.skinnedMesh = null;
    b.material = null;
    b.lod = lod;
    b.instances.clear();
    b.uploaded = false;
    b.prepared = false;
    s.batchMap.insert(meshKey, matKey, lod, s.batchCount);
    s.batchCount++;
    if (s.batchCount > s.batchPeak) s.batchPeak = s.batchCount;
    return b;
}

package(engine.scene) void reserveBatches(ref Scene3DState s, size_t cap) nothrow @nogc @trusted {
    import core.stdc.stdlib : abort, realloc;
    import core.stdc.string : memset;
    immutable old = s.batches.length;
    if (cap <= old) return;
    auto p = cast(Batch*) realloc(s.batches.ptr, cap * Batch.sizeof);
    if (p is null) abort();
    memset(p + old, 0, (cap - old) * Batch.sizeof);
    s.batches = p[0 .. cap];
    s.sortOrder.resize(cap);
    s.sortFarthest.resize(cap);
    s.batchMap.reserve(cap);
    foreach (i, ref b; s.batches[0 .. s.batchCount]) {
        immutable meshKey = b.skinnedMesh !is null
            ? cast(size_t) b.skinnedMesh : cast(size_t) b.mesh;
        s.batchMap.insert(meshKey, cast(size_t) b.material, b.lod, cast(uint) i);
    }
}

package(engine.scene) void releaseBatches(ref Scene3DState s) nothrow @nogc @trusted {
    import core.stdc.stdlib : free;
    foreach (ref b; s.batches)
        b.instances.release();
    free(s.batches.ptr);
    s.batches = null;
    s.batchCount = 0;
    s.sortOrder.release();
    s.sortFarthest.release();
    s.batchMap.release();
}

package(engine.scene) void rebuildSkinPaletteBindGroup(ref Scene3DState s) nothrow @nogc @trusted {
    auto zc = profileZone!"scene.create.bindGroup"();
    if (s.skinPaletteBg !is null) {
        wgpuBindGroupRelease(s.skinPaletteBg);
        s.skinPaletteBg = null;
    }
    WGPUBindGroupEntry entry;
    entry.binding = 0;
    entry.buffer = s.skinPaletteBuf;
    entry.offset = 0;
    entry.size = s.skinPaletteCapacity * Mat4.sizeof;
    WGPUBindGroupDescriptor desc;
    desc.layout = s.pipeline.skinBindGroupLayout;
    desc.entryCount = 1;
    desc.entries = &entry;
    s.skinPaletteBg = wgpuDeviceCreateBindGroup(s.device, &desc);
    if (s.skinPaletteBg is null) {
        import engine.core.log : fatal;
        fatal("Failed to create skin palette bind group");
    }
}

package(engine.scene) void ensureSkinPalettesUploaded(ref Scene3DState s) nothrow @nogc @trusted {
    if (s.skinPalettesUploaded || s.skinPaletteStaging.length == 0) return;
    if (s.skinPaletteStaging.length > s.skinPaletteCapacity) {
        size_t cap = s.skinPaletteCapacity ? s.skinPaletteCapacity : INITIAL_SKIN_PALETTE_MATRICES;
        while (cap < s.skinPaletteStaging.length) cap *= 2;
        destroyBuffer(s.skinPaletteBuf);
        s.skinPaletteBuf = createStorageBuffer(s.device, cap * Mat4.sizeof);
        s.skinPaletteCapacity = cap;
        rebuildSkinPaletteBindGroup(s);
    }
    wgpuQueueWriteBuffer(s.queue, s.skinPaletteBuf, 0, s.skinPaletteStaging[].ptr,
                         s.skinPaletteStaging.length * Mat4.sizeof);
    s.skinPalettesUploaded = true;
}

package(engine.scene) void uploadPendingBatches(ref Scene3DState s) nothrow @nogc @trusted {
    foreach (ref b; s.batches[0 .. s.batchCount]) {
        if (b.uploaded || b.instances.length == 0) continue;
        if (b.regionFrame == s.frameSerial && b.regionCount == b.instances.length) {
            rewriteBatchRegion(s, b);
            continue;
        }
        b.base = cast(uint) s.sharedStaging.length;
        b.regionFrame = s.frameSerial;
        b.regionCount = cast(uint) b.instances.length;
        immutable n = b.instances.length;
        s.sharedStaging.resize(b.base + n);
        s.sharedStaging[][b.base .. b.base + n] = b.instances[];
        b.uploaded = true;
    }
    flushSharedInstances(s);
}

package(engine.scene) void rewriteBatchRegion(ref Scene3DState s, ref Batch b) nothrow @nogc @trusted {
    immutable n = b.instances.length;
    s.sharedStaging[][b.base .. b.base + n] = b.instances[];
    b.uploaded = true;
    if (b.base + n <= s.sharedFlushed)
        wgpuQueueWriteBuffer(s.queue, s.sharedInstBuf, b.base * TexInstanceData.sizeof,
                             s.sharedStaging[].ptr + b.base, n * TexInstanceData.sizeof);
}

package(engine.scene) void flushSharedInstances(ref Scene3DState s) nothrow @nogc @trusted {
    immutable total = s.sharedStaging.length;
    if (total == s.sharedFlushed) return;
    if (total > s.sharedCapacity || s.sharedInstBuf is null) {
        size_t cap = s.sharedCapacity ? s.sharedCapacity : INITIAL_SHARED_INSTANCES;
        while (cap < total) cap *= 2;
        if (s.sharedInstBuf !is null) wgpuBufferRelease(s.sharedInstBuf);
        s.sharedInstBuf = createDynamicVertexBuffer(s.device, cap * TexInstanceData.sizeof);
        s.sharedCapacity = cap;
        s.sharedFlushed = 0;
    }
    wgpuQueueWriteBuffer(s.queue, s.sharedInstBuf, s.sharedFlushed * TexInstanceData.sizeof,
                         s.sharedStaging[].ptr + s.sharedFlushed, (total - s.sharedFlushed) * TexInstanceData.sizeof);
    s.sharedFlushed = total;
}

package(engine.scene) void ensureBatchUploaded(ref Scene3DState s, ref Batch b) @trusted {
    if (b.uploaded) return;
    if (b.regionFrame == s.frameSerial && b.regionCount == b.instances.length && b.instances.length > 0) {
        rewriteBatchRegion(s, b);
        return;
    }
    uploadPendingBatches(s);
}
