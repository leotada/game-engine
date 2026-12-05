/// Unit tests for `engine.assets.pak` (`GEPK` v2 compression, encryption, VFS, and `@nogc` reads).
module engine.assets.pak_tests;

version (unittest):

import core.stdc.stdlib : free;
import std.algorithm : canFind;
import std.file : exists, mkdirRecurse, rmdirRecurse, write;

import engine.assets.ktx2 : Ktx2Image, TextureCodec, writeKtx2;
import engine.assets.pak;

@safe:

@("pak: path normalization, obfuscation, wrong-key rejection, and VFS isolation")
unittest {
    scope (exit) unmountAssetPak();

    assert(normalizePakPath("./Assets\\Models//player_ship.glb") == "Assets/Models/player_ship.glb");
    assert(pakPathHash("./Assets\\Models//player_ship.glb") == pakPathHash("Assets/Models/player_ship.glb"));
    assert(pakPathHash("/Assets/Fonts/./DejaVuSansMono.ttf") == pakPathHash("Assets/Fonts/DejaVuSansMono.ttf"));

    const ubyte[] fakeGlb = cast(const(ubyte)[]) "glTF\x02\x00\x00\x00PLAYER_SHIP_GEOMETRY_BYTES_123456";
    const ubyte[] fakePng = cast(const(ubyte)[]) "\x89PNG\r\n\x1a\nIHDR_TUTORIAL_TEXTURE_DATA_987654";

    immutable ulong testKey = 0x1234_5678_9ABC_DEF0UL;
    auto pak = buildAssetPak([
        PakInput("Assets/Models/player_ship.glb", fakeGlb),
        PakInput("Assets/Tutorials/shield_tutorial.png", fakePng),
    ], testKey);

    // Neither plaintext file paths nor raw file magic headers may appear in the pak.
    assert(!pak.canFind(cast(const(ubyte)[]) "player_ship.glb"));
    assert(!pak.canFind(cast(const(ubyte)[]) "shield_tutorial.png"));
    assert(!pak.canFind(cast(const(ubyte)[]) "glTF"));
    assert(!pak.canFind(cast(const(ubyte)[]) "\x89PNG"));

    // Valid key extracts exact payloads across normalized path variants.
    ubyte[] outGlb;
    assert(readAssetFromPak(pak, testKey, "./Assets\\Models/player_ship.glb", outGlb));
    assert(outGlb == fakeGlb);

    ubyte[] outPng;
    assert(readAssetFromPak(pak, testKey, "Assets/Tutorials/shield_tutorial.png", outPng));
    assert(outPng == fakePng);

    // Wrong key is rejected by TOC validation.
    PakEntry[] badToc;
    assert(!parseAssetPakToc(pak, testKey ^ 1UL, badToc));
    assert(!readAssetFromPak(pak, testKey ^ 1UL, "Assets/Models/player_ship.glb", outGlb));
    assert(!mountAssetPak(pak, testKey ^ 1UL, false));

    // Disk isolation when mounted with allowDiskFallback = false.
    immutable string tmpDir = "build/test_pak_tmp";
    if (exists(tmpDir)) rmdirRecurse(tmpDir);
    mkdirRecurse(tmpDir);
    scope (exit) {
        if (exists(tmpDir)) rmdirRecurse(tmpDir);
    }
    immutable string diskOnlyFile = tmpDir ~ "/loose_asset.txt";
    write(diskOnlyFile, "loose disk data");

    assert(mountAssetPak(pak, testKey, false));
    assert(isAssetPakMounted());
    assert(assetExists("Assets/Models/player_ship.glb"));
    assert(!assetExists(diskOnlyFile));

    ubyte[] vfsBytes;
    assert(readAssetBytes("Assets/Tutorials/shield_tutorial.png", vfsBytes));
    assert(vfsBytes == fakePng);
    assert(!readAssetBytes(diskOnlyFile, vfsBytes));

    // Directory packing round-trip.
    write(tmpDir ~ "/sub.bin", cast(const(ubyte)[]) "BINARY_PAYLOAD_XYZ");
    auto dirPak = packDirectoryToPak(tmpDir, testKey, "GameAssets");
    assert(pakContains(dirPak, testKey, "GameAssets/loose_asset.txt"));
    assert(pakContains(dirPak, testKey, "GameAssets/sub.bin"));
    ubyte[] subBytes;
    assert(readAssetFromPak(dirPak, testKey, "GameAssets/sub.bin", subBytes));
    assert(subBytes == cast(const(ubyte)[]) "BINARY_PAYLOAD_XYZ");

    unmountAssetPak();
    assert(!isAssetPakMounted());
    assert(assetExists(diskOnlyFile));
    assert(readAssetBytes(diskOnlyFile, vfsBytes));
    assert(vfsBytes == cast(const(ubyte)[]) "loose disk data");
}

@("pak: GEPK v2 zstd compression, store-if-not-smaller, v1 rejection, and @nogc reads")
unittest {
    scope (exit) unmountAssetPak();

    // 1. Compressible JSON/scene payload (>64B, repetitive)
    ubyte[] jsonData = new ubyte[8192];
    foreach (i, ref b; jsonData) {
        b = cast(ubyte)('A' + (i % 8));
    }

    // 2. Precompressed PNG header + pseudo-random entropy bytes (must stay stored)
    ubyte[] pngData = new ubyte[512];
    pngData[0 .. 8] = cast(const(ubyte)[]) "\x89PNG\r\n\x1a\n";
    ulong rng = 0x1357_2468_ABCD_EF01UL;
    foreach (i; 8 .. pngData.length) {
        rng = rng * 6364136223846793005UL + 1442695040888963407UL;
        pngData[i] = cast(ubyte)(rng >> 56);
    }

    // 3. High-entropy non-magic payload (zstd cannot shrink -> must fall back to stored)
    ubyte[] randomData = new ubyte[512];
    foreach (i, ref b; randomData) {
        rng = rng * 6364136223846793005UL + 1442695040888963407UL;
        b = cast(ubyte)(rng >> 56);
    }

    // 4. Unsupercompressed KTX2 (scheme == 0) with repetitive texels -> compresses as zstd
    Ktx2Image rawKtx;
    rawKtx.width = 16;
    rawKtx.height = 16;
    rawKtx.codec = TextureCodec.rgba8;
    ubyte[] rawTexels = new ubyte[16 * 16 * 4];
    rawTexels[] = 0x42;
    rawKtx.levels = [rawTexels];
    const ubyte[] ktxRaw = writeKtx2(rawKtx, 0);

    // 5. Supercompressed KTX2 (scheme == 2) -> skipped by magic fast-path, stored as-is
    const ubyte[] ktxZstd = writeKtx2(rawKtx, 3);

    // 6. Empty and tiny (<64B) entries
    const ubyte[] emptyData = [];
    const ubyte[] tinyData = cast(const(ubyte)[]) "tiny";

    immutable ulong key = 0xCAFE_BABE_1234_5678UL;
    auto pak = buildAssetPak([
        PakInput("Assets/scene.dfscene", jsonData),
        PakInput("Assets/tex.png", pngData),
        PakInput("Assets/noise.bin", randomData),
        PakInput("Assets/raw.ktx2", ktxRaw),
        PakInput("Assets/zstd.ktx2", ktxZstd),
        PakInput("Assets/empty.txt", emptyData),
        PakInput("Assets/tiny.txt", tinyData),
    ], key);

    PakEntry[] entries;
    assert(parseAssetPakToc(pak, key, entries));
    assert(entries.length == 7);

    assert(entries[0].compression == PakCompression.zstd);
    assert(entries[0].size == jsonData.length);
    assert(entries[0].packedSize < entries[0].size);

    assert(entries[1].compression == PakCompression.stored);
    assert(entries[1].packedSize == pngData.length);

    assert(entries[2].compression == PakCompression.stored);
    assert(entries[2].packedSize == randomData.length);

    assert(entries[3].compression == PakCompression.zstd);
    assert(entries[3].packedSize < ktxRaw.length);

    assert(entries[4].compression == PakCompression.stored);
    assert(entries[4].packedSize == ktxZstd.length);

    assert(entries[5].compression == PakCompression.stored && entries[5].size == 0);
    assert(entries[6].compression == PakCompression.stored && entries[6].size == tinyData.length);

    const stats = computePakStats(entries);
    assert(stats.entryCount == 7);
    assert(stats.compressedCount == 2);
    assert(stats.storedCount == 5);
    assert(stats.packedBytes < stats.rawBytes);

    // Mount and verify GC + @nogc round-trips return exact original sizes and bytes
    assert(mountAssetPak(pak, key, false));

    ubyte[] outBuf;
    assert(readAssetBytes("Assets/scene.dfscene", outBuf) && outBuf == jsonData);
    assert(readAssetBytes("Assets/tex.png", outBuf) && outBuf == pngData);
    assert(readAssetBytes("Assets/noise.bin", outBuf) && outBuf == randomData);
    assert(readAssetBytes("Assets/raw.ktx2", outBuf) && outBuf == ktxRaw);
    assert(readAssetBytes("Assets/zstd.ktx2", outBuf) && outBuf == ktxZstd);
    assert(readAssetBytes("Assets/empty.txt", outBuf) && outBuf.length == 0);
    assert(readAssetBytes("Assets/tiny.txt", outBuf) && outBuf == tinyData);

    () @trusted {
        ubyte* ptr = null;
        size_t len = 0;
        assert(readMountedAssetNoGc("Assets/scene.dfscene", ptr, len) == PakReadResult.found);
        scope (exit) if (ptr !is null) free(ptr);
        assert(len == jsonData.length);
        assert(ptr[0 .. len] == jsonData);
    }();

    () @trusted {
        ubyte* ptr = null;
        size_t len = 0;
        assert(readMountedAssetNoGc("Assets/tex.png", ptr, len) == PakReadResult.found);
        scope (exit) if (ptr !is null) free(ptr);
        assert(len == pngData.length);
        assert(ptr[0 .. len] == pngData);
    }();

    // GEPK v1 headers are explicitly rejected
    ubyte[] v1Header = pak.dup;
    v1Header[4] = 1;
    v1Header[5] = 0;
    v1Header[6] = 0;
    v1Header[7] = 0;
    PakEntry[] v1Entries;
    assert(!parseAssetPakToc(v1Header, key, v1Entries));
    assert(!mountAssetPak(v1Header, key, false));

    // Corrupted compressed payload fails cleanly without leaking
    ubyte[] corruptPak = pak.dup;
    corruptPak[cast(size_t) entries[0].offset] ^= 0xFF;
    assert(!readAssetFromPak(corruptPak, key, "Assets/scene.dfscene", outBuf));
    assert(mountAssetPak(corruptPak, key, false));
    assert(!readAssetBytes("Assets/scene.dfscene", outBuf));
    () @trusted {
        ubyte* ptr = null;
        size_t len = 0;
        assert(readMountedAssetNoGc("Assets/scene.dfscene", ptr, len) == PakReadResult.missing);
        assert(ptr is null && len == 0);
    }();
}

@("pak: VFS loaders read LUT, splines, scene, and prefab from mounted GEPK v2 without disk")
unittest {
    import engine.assets.cube_lut : loadCubeLut;
    import engine.scene.prefab : loadPrefabFile;
    import engine.scene.scene_file : loadSceneFile;
    import engine.scene.splines : loadSplineSetFile;

    scope (exit) unmountAssetPak();

    immutable string lutText =
        "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
    immutable string splineKdl =
        "splines format=\"game-engine.splines\" version=1 {\n    spline \"track\" {\n        point (0, 0, 0)\n        point (10, 0, 0)\n    }\n}\n";
    immutable string sceneKdl =
        "scene \"PakOnly\"\nentity \"Box\" pos=(0, 0, 0) {\n    cube\n}\n";

    immutable ulong key = 0x9988_7766_5544_3322UL;
    auto pak = buildAssetPak([
        PakInput("Assets/luts/grade.cube", cast(const(ubyte)[]) lutText),
        PakInput("Assets/tracks/main.splines.kdl", cast(const(ubyte)[]) splineKdl),
        PakInput("Assets/scenes/level.dfscene", cast(const(ubyte)[]) sceneKdl),
        PakInput("Assets/prefabs/crate.dfscene", cast(const(ubyte)[]) sceneKdl),
    ], key);

    assert(mountAssetPak(pak, key, false));

    string lutErr;
    const lut = loadCubeLut("Assets/luts/grade.cube", lutErr);
    assert(lut.valid && lutErr.length == 0, lutErr);

    const splines = loadSplineSetFile("Assets/tracks/main.splines.kdl");
    assert(splines.paths.length == 1);

    const scene = loadSceneFile("Assets/scenes/level.dfscene");
    assert(scene.meta.name == "PakOnly" && scene.entities.length == 1);

    const prefab = loadPrefabFile("Assets/prefabs/crate.dfscene");
    assert(prefab.meta.name == "PakOnly" && prefab.entities.length == 1);
}
