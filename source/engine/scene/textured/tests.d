/// Unit tests for `Scene3DTextured` batching, culling, skinned packing, and warmup keys.
module engine.scene.textured.tests;

import engine.core.podbuf : PodBuffer;
import engine.gpu.pipeline : BlendMode, RenderState, TexInstanceData;
import engine.gpu.shadow : pointLightFaceVPs;
import engine.gpu.skinned : SkinnedMesh;
import engine.graphics.material : Material;
import engine.graphics.texmesh : TexMesh;
import engine.math.bounds : BoundingSphere;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.light : LightSet;
import engine.scene.pipeline_warmup : MeshLayout, PipelineKey, PipelineKind, WarmupDraw;
import engine.scene.textured.batching : findOrAdd, findOrAddKey, findOrAddSkinned, releaseBatches, reserveBatches;
import engine.scene.textured.shadows : resolveLightsForShadows;
import engine.scene.textured.state;
import engine.scene.textured.types;

@safe:

@("scene3dTextured.batchMap") @safe unittest {
    BatchMap map;
    map.reserve(4);
    assert(map.find(1, 2, 0) == BatchMap.none);
    assert(map.insert(1, 2, 0, 0));
    assert(map.insert(1, 2, 1, 1));
    assert(map.insert(3, 2, 0, 2));
    assert(map.find(1, 2, 0) == 0);
    assert(map.find(1, 2, 1) == 1);
    assert(map.find(3, 2, 0) == 2);
    assert(map.find(3, 4, 0) == BatchMap.none);

    map.reset();
    assert(map.find(1, 2, 0) == BatchMap.none);
    assert(map.insert(1, 2, 0, 7));
    assert(map.find(1, 2, 0) == 7);

    map.reset();
    foreach (uint k; 0 .. 16)
        assert(map.insert(k * 16, 0, 0, k));
    foreach (uint k; 0 .. 16)
        assert(map.find(k * 16, 0, 0) == k);
    assert(!map.insert(999, 0, 0, 99));

    assert(map.batchCapacity == 8);
    map.reserve(64);
    assert(map.batchCapacity == 64);
    assert(map.find(0, 0, 0) == BatchMap.none);
    foreach (uint k; 0 .. 64)
        assert(map.insert(k * 16, 0, 0, k));
    foreach (uint k; 0 .. 64)
        assert(map.find(k * 16, 0, 0) == k);
    map.release();
    assert(map.find(0, 0, 0) == BatchMap.none);
}

@("scene3dTextured.batchTableGrows") unittest {
    import engine.scene.scene3d_textured : Scene3DTextured;
    auto s = new Scene3DTextured;
    reserveBatches(s.st, 4);
    auto meshes = new TexMesh[40];
    auto mats = new Material[3];
    foreach (i; 0 .. 40) {
        auto b = findOrAdd(s.st, meshes[i], mats[i % 3], cast(ubyte)(i % 2));
        assert(b !is null, "a full table must grow, not drop the draw");
        b.instances.put(TexInstanceData.init);
    }
    assert(s.st.batchCount == 40);
    assert(s.st.batches.length == 64);
    assert(s.st.sortOrder.length == 64 && s.st.sortFarthest.length == 64);

    foreach (i; 0 .. 40) {
        auto b = findOrAdd(s.st, meshes[i], mats[i % 3], cast(ubyte)(i % 2));
        assert(b is &s.st.batches[i]);
        assert(b.mesh is &meshes[i] && b.material is &mats[i % 3]);
        assert(b.instances.length == 1);
    }

    SkinnedMesh skinned;
    auto sb = findOrAddSkinned(s.st, skinned, mats[0]);
    assert(sb !is null && sb.skinnedMesh is &skinned && sb.mesh is null);
    assert(findOrAddSkinned(s.st, skinned, mats[0]) is sb);
    assert(s.st.batchCount == 41);

    auto st = s.batchStats();
    assert(st.used == 41 && st.peak == 41 && st.capacity == 64);
    assert(st.growths == 3 && st.droppedDraws == 0);

    s.st.batchCount = 0;
    s.st.batchMap.reset();
    assert(findOrAdd(s.st, meshes[0], mats[0], 0) !is null);
    st = s.batchStats();
    assert(st.used == 1 && st.peak == 41 && st.capacity == 64);
    releaseBatches(s.st);
    assert(s.st.batches.length == 0);
}

@("scene3dTextured.batchTableHardCeiling") unittest {
    import engine.scene.scene3d_textured : Scene3DTextured;
    auto s = new Scene3DTextured;
    reserveBatches(s.st, Scene3DTextured.MAX_BATCHES_HARD);
    foreach (size_t k; 1 .. Scene3DTextured.MAX_BATCHES_HARD + 1)
        assert(findOrAddKey(s.st, k, 0, 0) !is null);
    assert(findOrAddKey(s.st, 1, 0, 0) is &s.st.batches[0]);
    assert(findOrAddKey(s.st, 0, 0, 0) is null);
    assert(findOrAddKey(s.st, 0, 1, 0) is null);
    assert(s.stats().droppedDraws == 2);
    immutable st = s.batchStats();
    assert(st.used == Scene3DTextured.MAX_BATCHES_HARD && st.capacity == Scene3DTextured.MAX_BATCHES_HARD);
    assert(st.growths == 0 && st.droppedDraws == 2);
    releaseBatches(s.st);
}

@safe unittest {
    LightSet ls;
    ls.spotCount = 2;
    ls.spots[0].position = Vec3(0, 5, 0);
    ls.spots[0].direction = Vec3(0, -1, 0);
    ls.spots[0].range = 40.0f;
    ls.spots[0].outerConeDeg = 30.0f;
    ls.spots[0].castShadows = true;
    ls.spots[1].castShadows = true;
    auto customVP = Mat4.translation(1, 2, 3);
    ls.spots[1].viewProj = customVP;

    auto resolved = resolveLightsForShadows(ls);
    assert(resolved.spots[0].viewProj.m != Mat4.identity().m);
    assert(resolved.spots[1].viewProj.m == customVP.m);
}

@("scene3dTextured.partition") @safe nothrow @nogc unittest {
    TexInstanceData[6] items;
    foreach (i, ref it; items) it.model[12] = i;
    immutable ubyte[6] classes = [3, 0, 2, 1, 0, 2];
    TexInstanceData[6] scratch;
    immutable counts = partitionByClass(items[], classes[], scratch[]);
    assert(counts == [2, 1, 2, 1]);
    immutable float[6] expected = [1, 4, 3, 2, 5, 0];
    foreach (i; 0 .. 6) assert(items[i].model[12] == expected[i]);
}

@("scene3dTextured.lightCasters") unittest {
    TexInstanceData[5] items;
    immutable float[5] xs = [3, 8, 12, 30, -4];
    foreach (i, ref it; items) {
        it.model[] = 0;
        it.model[0] = it.model[5] = it.model[10] = it.model[15] = 1;
        it.model[12] = xs[i];
    }
    immutable local = BoundingSphere(Vec3(0, 0, 0), 1);
    immutable vps = pointLightFaceVPs(Vec3(0, 0, 0), 0.1f, 10.0f);
    Frustum[6] views;
    foreach (f; 0 .. 6) views[f] = Frustum.fromViewProj(vps[f]);

    PodBuffer!TexInstanceData staging;
    PodBuffer!uint cand;
    PodBuffer!BoundingSphere spheres;
    CasterRange[6] ranges;
    gatherLightCasters(items[], local, Vec3(0, 0, 0), 10, views[], staging, ranges[], cand, spheres);

    uint total = 0, plusX = 0, minusX = 0;
    foreach (f; 0 .. 6) {
        total += ranges[f].count;
        foreach (ref it; staging[][ranges[f].first .. ranges[f].first + ranges[f].count]) {
            assert(it.model[12] != 12 && it.model[12] != 30);
            if (it.model[12] > 0) plusX++;
            else minusX++;
        }
        if (f > 0) assert(ranges[f].first == ranges[f - 1].first + ranges[f - 1].count);
    }
    assert(plusX >= 2 && minusX >= 1);
    assert(total < 12 && total == staging.length);
    staging.release();
    cand.release();
    spheres.release();
}

@("scene3dTextured.skinnedPackingAndPoseCulling") @safe unittest {
    import std.math : abs;

    TexInstanceData inst;
    inst.model = Mat4.translation(1.0f, 2.0f, 3.0f).m;
    immutable worldPose = BoundingSphere(Vec3(12.0f, 0.5f, -4.0f), 1.75f);
    inst.model[3] = packSkinnedOffsetAndRadius(1340u, worldPose.radius);
    inst.model[7] = worldPose.center.x;
    inst.model[11] = worldPose.center.y;
    inst.model[15] = worldPose.center.z;

    assert(unpackSkinnedPaletteOffset(inst) == 1340u);
    immutable unpacked = unpackSkinnedWorldSphere(inst);
    assert(unpacked.center == worldPose.center);
    assert(unpacked.radius >= worldPose.radius && unpacked.radius < worldPose.radius + 0.05f);

    Mat4[2] pal = [Mat4.translation(0, 0, 0), Mat4.translation(10, 0, 0)];
    immutable est = estimatePoseSphereFromPalette(BoundingSphere(Vec3(0, 1, 0), 1.0f), pal[]);
    assert(abs(est.center.x - 5.0f) < 1e-4f);
    assert(est.radius >= 6.0f);

    TexInstanceData[2] items;
    items[0].model = Mat4.translation(50, 0, 0).m;
    items[0].model[3] = packSkinnedOffsetAndRadius(0, 1.0f);
    items[0].model[7] = 2.0f; items[0].model[11] = 0.0f; items[0].model[15] = 0.0f;

    items[1].model = Mat4.translation(0, 0, 0).m;
    items[1].model[3] = packSkinnedOffsetAndRadius(64, 1.0f);
    items[1].model[7] = 40.0f; items[1].model[11] = 0.0f; items[1].model[15] = 0.0f;

    immutable vps = pointLightFaceVPs(Vec3(0, 0, 0), 0.1f, 10.0f);
    Frustum[6] views;
    foreach (f; 0 .. 6) views[f] = Frustum.fromViewProj(vps[f]);

    PodBuffer!TexInstanceData staging;
    PodBuffer!uint cand;
    PodBuffer!BoundingSphere spheres;
    CasterRange[6] ranges;
    gatherLightCasters(items[], BoundingSphere.init, Vec3(0, 0, 0), 10.0f, views[],
                       staging, ranges[], cand, spheres, true);

    bool saw0 = false, saw1 = false;
    foreach (ref it; staging[]) {
        immutable off = unpackSkinnedPaletteOffset(it);
        if (off == 0) saw0 = true;
        if (off == 64) saw1 = true;
    }
    assert(saw0 && !saw1);
    staging.release();
    cand.release();
    spheres.release();
}

@("scene3d.transmissivePassClassification") @safe unittest {
    Material opaqueMat;
    assert(renderPassOf(opaqueMat) == 0);

    Material ssrMat;
    ssrMat.ssr = true;
    assert(renderPassOf(ssrMat) == 1);

    Material glassMat;
    glassMat.transmissive = true;
    assert(glassMat.renderState.depthWrite);
    assert(renderPassOf(glassMat) == 2);

    Material alphaMat;
    alphaMat.renderState = RenderState(BlendMode.alpha, false);
    assert(renderPassOf(alphaMat) == 2);

    Material additiveMat;
    additiveMat.renderState = RenderState(BlendMode.additive, false);
    assert(renderPassOf(additiveMat) == 3);
}

version (unittest) private struct KeySink {
    PipelineKey[8] keys;
    uint count;
    void put(PipelineKey k) nothrow @nogc @safe { keys[count++] = k; }
}

@("scene3d.warmupKeys.colorVariants") @system unittest {
    import engine.scene.scene3d_textured : Scene3DTextured;
    auto scene = new Scene3DTextured;
    KeySink sink;
    void collect(ref const Material m, MeshLayout layout, bool closed, WarmupDraw draw, ubyte aoPass,
                 bool ssrAo, bool shadows = false) {
        sink = KeySink.init;
        scene.warmupKeys(m, layout, closed, false, draw, aoPass, ssrAo, shadows, (k) { sink.put(k); });
    }

    Material opaque;
    opaque.renderState.blend = BlendMode.opaque;
    collect(opaque, MeshLayout.stride32, false, WarmupDraw.batch, 0, false);
    assert(sink.count == 1 && sink.keys[0].kind == PipelineKind.color);
    assert(sink.keys[0].state.blend == BlendMode.opaque && !sink.keys[0].state.ambientAlpha);

    scene.st.decalsAttached = true;
    collect(opaque, MeshLayout.stride48, false, WarmupDraw.batch, 1, true);
    assert(sink.count == 1 && sink.keys[0].layout == MeshLayout.stride48);
    assert(sink.keys[0].state.decals && sink.keys[0].state.ambientAlpha);

    Material plain;
    collect(plain, MeshLayout.stride32, false, WarmupDraw.batch, 1, true);
    assert(sink.count == 1 && !sink.keys[0].state.ambientAlpha);
    collect(plain, MeshLayout.stride32, false, WarmupDraw.batch, 2, true);
    assert(sink.count == 1 && sink.keys[0].state.ambientAlpha);

    Material ssr;
    ssr.ssr = true;
    ssr.renderState.blend = BlendMode.opaque;
    collect(ssr, MeshLayout.stride32, false, WarmupDraw.batch, 1, true);
    assert(sink.count == 2);
    assert(sink.keys[0].state.ambientAlpha && !sink.keys[0].state.depthEqual);
    assert(sink.keys[1].state.ambientAlpha && sink.keys[1].state.depthEqual);
    collect(ssr, MeshLayout.stride32, false, WarmupDraw.batch, 1, false);
    assert(sink.count == 1 && !sink.keys[0].state.ambientAlpha);
    collect(ssr, MeshLayout.stride32, false, WarmupDraw.staticCpu, 1, false);
    assert(sink.count == 1 && sink.keys[0].state.ambientAlpha);
    collect(ssr, MeshLayout.stride32, false, WarmupDraw.staticGpu, 1, false);
    assert(sink.count == 2 && sink.keys[0].kind == PipelineKind.staticCull && sink.keys[1].state.ambientAlpha);

    Material spark;
    spark.renderState = RenderState(BlendMode.additive, false);
    collect(spark, MeshLayout.stride32, false, WarmupDraw.batch, 2, true);
    assert(sink.count == 1 && !sink.keys[0].state.decals && !sink.keys[0].state.ambientAlpha);
    assert(sink.keys[0].state.blend == BlendMode.additive);

    Material leaf;
    leaf.renderState.doubleSided = true;
    collect(leaf, MeshLayout.stride32, true, WarmupDraw.batch, 0, false);
    assert(!sink.keys[0].state.doubleSided);
    collect(leaf, MeshLayout.stride32, false, WarmupDraw.batch, 0, false);
    assert(sink.keys[0].state.doubleSided);

    Material skin;
    skin.surfaceShader = 5;
    collect(skin, MeshLayout.skinned, false, WarmupDraw.batch, 0, false);
    assert(sink.keys[0].shaderId == 0 && sink.keys[0].layout == MeshLayout.skinned);
}

@("scene3d.warmupKeys.shadowVariants") @system unittest {
    import engine.scene.scene3d_textured : Scene3DTextured;
    auto scene = new Scene3DTextured;
    KeySink sink;
    void collect(ref const Material m, MeshLayout layout, bool closed) {
        sink = KeySink.init;
        scene.warmupKeys(m, layout, closed, false, WarmupDraw.batch, 0, false, true, (k) { sink.put(k); });
    }

    Material opaque;
    collect(opaque, MeshLayout.stride32, false);
    assert(sink.count == 2 && sink.keys[1].kind == PipelineKind.shadowBase);

    Material masked;
    masked.renderState.alphaMask = true;
    masked.renderState.doubleSided = true;
    collect(masked, MeshLayout.stride48, true);
    assert(sink.count == 3 && sink.keys[2].kind == PipelineKind.shadowMasked);
    assert(sink.keys[2].layout == MeshLayout.stride48 && !sink.keys[2].doubleSided);
    collect(masked, MeshLayout.skinned, true);
    assert(sink.count == 3 && sink.keys[2].layout == MeshLayout.skinned && sink.keys[2].doubleSided);

    Material glow;
    glow.renderState = RenderState(BlendMode.additive, false);
    collect(glow, MeshLayout.stride32, false);
    assert(sink.count == 1);
}
