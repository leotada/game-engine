/// Encrypted / obfuscated asset container (`GEPK` v2) and runtime VFS loader.
///
/// Packs asset files into a single binary container where path strings are never
/// stored in plaintext (indexed only by normalized FNV-1a 64-bit hashes),
/// compressible payloads are zstd-compressed before encryption (per-entry
/// "store if not smaller" rule), and both the table of contents and every asset
/// payload are stream-encrypted with a SplitMix64 XOR keystream keyed by a
/// 64-bit build key and per-entry salt.
///
/// When mounted via `mountAssetPak` / `mountAssetPakFile`, callers using
/// `readAssetBytes` / `assetExists` (and `WorldStreamer` via `readMountedAssetNoGc`)
/// transparently decrypt and decompress bytes from memory instead of loose files on disk.
module engine.assets.pak;

import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;
import std.algorithm : sort;
import std.exception : enforce;
import std.file : dirEntries, exists, isDir, isFile, read, SpanMode;
import std.path : absolutePath, buildPath, relativePath;

import engine.assets.zstd : zstdCompress, zstdCompressBound, zstdContentSize, zstdDecompress;
import engine.core.gc : gcReclaimToOs;

@safe:

enum ulong DEFAULT_ASSET_PAK_KEY = 0x4745_504B_5052_4F54UL;
enum uint GEPK_VERSION = 2;
enum int DEFAULT_PAK_COMPRESSION_LEVEL = 3;

private enum ubyte[4] GEPK_MAGIC = [0x47, 0x45, 0x50, 0x4B]; // "GEPK"
private enum size_t HEADER_SIZE = 16;
private enum size_t ENTRY_SIZE = 40;
private enum size_t TOC_TAG_SIZE = 8;
private enum ulong TOC_TAG_VALUE = 0x5645_5249_4659_3031UL;
private enum ulong TOC_SALT_ID = 0x4745_504B_544F_4331UL;
private enum size_t MIN_COMPRESS_INPUT_BYTES = 64;
private enum size_t PAK_TRANSIENT_RECLAIM_THRESHOLD = 16 * 1024 * 1024;

/// Per-entry payload storage method inside a `GEPK` v2 archive.
enum PakCompression : ubyte {
    stored = 0,
    zstd = 1,
}

/// Input file entry passed to `buildAssetPak`.
struct PakInput {
    string path;
    const(ubyte)[] data;
}

/// Decoded table-of-contents entry inside a `GEPK` v2 archive.
struct PakEntry {
    ulong pathHash;
    ulong offset;
    ulong size;         /// Original (uncompressed) asset size in bytes.
    ulong packedSize;   /// Stored byte size inside the pak (equals `size` when `stored`).
    PakCompression compression = PakCompression.stored;
}

/// Summary statistics computed from a decoded `GEPK` TOC.
struct PakStats {
    size_t entryCount;
    size_t compressedCount;
    size_t storedCount;
    ulong rawBytes;
    ulong packedBytes;
}

private struct MountedAssetPak {
    bool mounted = false;
    bool allowDiskFallback = false;
    ulong key = 0;
    const(ubyte)[] rawBytes;
    PakEntry[] entries;
}

private __gshared MountedAssetPak g_mountedPak;
private shared size_t g_pakTransientGcBytes = 0;

/// Compute aggregate raw vs packed statistics from decoded TOC entries.
PakStats computePakStats(scope const(PakEntry)[] entries) pure nothrow @nogc {
    PakStats s;
    s.entryCount = entries.length;
    foreach (ref e; entries) {
        s.rawBytes += e.size;
        s.packedBytes += e.packedSize;
        if (e.compression == PakCompression.zstd)
            ++s.compressedCount;
        else
            ++s.storedCount;
    }
    return s;
}

private void writeU32LE(scope ubyte[] dst, uint v) pure nothrow @nogc {
    dst[0] = cast(ubyte)(v & 0xFF); dst[1] = cast(ubyte)((v >> 8) & 0xFF);
    dst[2] = cast(ubyte)((v >> 16) & 0xFF); dst[3] = cast(ubyte)((v >> 24) & 0xFF);
}

private uint readU32LE(scope const(ubyte)[] src) pure nothrow @nogc {
    return cast(uint) src[0] | (cast(uint) src[1] << 8)
        | (cast(uint) src[2] << 16) | (cast(uint) src[3] << 24);
}

private void writeU64LE(scope ubyte[] dst, ulong v) pure nothrow @nogc {
    foreach (i; 0 .. 8) dst[i] = cast(ubyte)((v >> (i * 8)) & 0xFF);
}

private ulong readU64LE(scope const(ubyte)[] src) pure nothrow @nogc {
    ulong v = 0;
    foreach (i; 0 .. 8) v |= cast(ulong) src[i] << (i * 8);
    return v;
}

private bool isSep(char c) pure nothrow @nogc { return c == '/' || c == '\\'; }

/// Normalize a relative asset path into canonical forward-slash form
/// (e.g. `./Assets\\Models//ship.glb` -> `Assets/Models/ship.glb`).
string normalizePakPath(scope const(char)[] path) pure {
    char[] outChars;
    outChars.reserve(path.length);

    size_t i = 0;
    bool firstSeg = true;
    while (i < path.length) {
        while (i < path.length && isSep(path[i])) {
            i++;
        }
        if (i >= path.length) break;

        size_t start = i;
        while (i < path.length && !isSep(path[i])) {
            i++;
        }
        auto seg = path[start .. i];
        if (seg == ".") continue;

        if (!firstSeg) outChars ~= '/';
        outChars ~= seg;
        firstSeg = false;
    }
    return outChars.idup;
}

/// Compute normalized FNV-1a 64-bit hash of a relative asset path without allocating.
ulong pakPathHash(scope const(char)[] path) pure nothrow @nogc {
    ulong h = 0xcbf29ce484222325UL;
    enum ulong FNV_PRIME = 0x100000001b3UL;
    size_t i = 0;
    bool firstSeg = true;
    while (i < path.length) {
        while (i < path.length && isSep(path[i])) i++;
        if (i >= path.length) break;
        size_t start = i;
        while (i < path.length && !isSep(path[i])) i++;
        auto seg = path[start .. i];
        if (seg == ".") continue;
        if (!firstSeg) { h ^= cast(ulong) '/'; h *= FNV_PRIME; }
        foreach (char c; seg) { h ^= cast(ulong) cast(ubyte) c; h *= FNV_PRIME; }
        firstSeg = false;
    }
    return h;
}

/// Symmetric SplitMix64 XOR stream cipher used to obfuscate TOC and payloads.
void pakCrypt(scope ubyte[] data, ulong key, ulong pathHash, ulong salt) pure nothrow @nogc {
    ulong state = key ^ pathHash ^ salt ^ 0xA076_1D64_78BD_642FUL;
    size_t i = 0;
    while (i + 8 <= data.length) {
        state += 0x9E37_79B9_7F4A_7C15UL;
        ulong z = state;
        z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL;
        z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL;
        ulong ks = z ^ (z >> 31);
        foreach (b; 0 .. 8) data[i + b] ^= cast(ubyte)((ks >> (b * 8)) & 0xFF);
        i += 8;
    }
    if (i < data.length) {
        state += 0x9E37_79B9_7F4A_7C15UL;
        ulong z = state;
        z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL;
        z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL;
        ulong ks = z ^ (z >> 31);
        size_t b = 0;
        while (i < data.length) { data[i] ^= cast(ubyte)((ks >> (b * 8)) & 0xFF); i++; b++; }
    }
}

/// Fast-path check for payloads that are already entropy-coded (PNG, JPG, OGG, WebP, Zstd, Gzip, Zip,
/// and KTX2 with non-zero supercompressionScheme). Uncompressed KTX2 (`scheme == 0`) still compresses.
private bool isPrecompressedMagic(scope const(ubyte)[] data) pure nothrow @nogc {
    if (data.length >= 8 && data[0 .. 8] == cast(const(ubyte)[]) "\x89PNG\r\n\x1a\n")
        return true;
    if (data.length >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF)
        return true;
    if (data.length >= 4 && data[0 .. 4] == cast(const(ubyte)[]) "OggS")
        return true;
    if (data.length >= 12
        && data[0 .. 4] == cast(const(ubyte)[]) "RIFF"
        && data[8 .. 12] == cast(const(ubyte)[]) "WEBP")
        return true;
    if (data.length >= 4 && data[0] == 0x28 && data[1] == 0xB5 && data[2] == 0x2F && data[3] == 0xFD)
        return true;
    if (data.length >= 2 && data[0] == 0x1F && data[1] == 0x8B)
        return true;
    if (data.length >= 4 && data[0] == 'P' && data[1] == 'K' && data[2] == 0x03 && data[3] == 0x04)
        return true;
    if (data.length >= 48
        && data[0 .. 12] == cast(const(ubyte)[]) "\xABKTX 20\xBB\r\n\x1A\n"
        && readU32LE(data[44 .. 48]) != 0)
        return true;
    return false;
}

/// Build an encrypted `GEPK` v2 container from in-memory inputs, compressing each
/// entry with zstd before encryption when smaller (`compressionLevel == 0` disables compression).
ubyte[] buildAssetPak(
    scope const(PakInput)[] inputs,
    ulong key,
    uint tocSeed = 0x4745_504BU,
    int compressionLevel = DEFAULT_PAK_COMPRESSION_LEVEL
) @safe {
    immutable size_t count = inputs.length;
    immutable size_t tocBytesLen = count * ENTRY_SIZE + TOC_TAG_SIZE;
    immutable size_t dataStart = HEADER_SIZE + tocBytesLen;

    ulong[] hashes = new ulong[count];
    const(ubyte)[][] payloads = new const(ubyte)[][count];
    PakCompression[] methods = new PakCompression[count];

    ubyte[] compressScratch;
    size_t totalPayload = 0;

    foreach (idx, ref inp; inputs) {
        immutable ulong h = pakPathHash(inp.path);
        foreach (prev; hashes[0 .. idx]) {
            enforce(prev != h, "buildAssetPak: duplicate or colliding normalized path hash for " ~ inp.path);
        }
        hashes[idx] = h;

        const(ubyte)[] chosen = inp.data;
        PakCompression method = PakCompression.stored;

        if (compressionLevel > 0
            && inp.data.length >= MIN_COMPRESS_INPUT_BYTES
            && !isPrecompressedMagic(inp.data))
        {
            immutable size_t bound = zstdCompressBound(inp.data.length);
            if (compressScratch.length < bound) {
                compressScratch = new ubyte[bound];
            }
            size_t written = 0;
            if (zstdCompress(inp.data, compressScratch, compressionLevel, written)
                && written > 0
                && written < inp.data.length)
            {
                chosen = compressScratch[0 .. written].dup;
                method = PakCompression.zstd;
            }
        }

        payloads[idx] = chosen;
        methods[idx] = method;
        totalPayload += chosen.length;
    }

    ubyte[] pak = new ubyte[dataStart + totalPayload];
    pak[0 .. 4] = GEPK_MAGIC[];
    writeU32LE(pak[4 .. 8], GEPK_VERSION);
    writeU32LE(pak[8 .. 12], cast(uint) count);
    writeU32LE(pak[12 .. 16], tocSeed);

    size_t cursor = dataStart;
    foreach (idx, ref inp; inputs) {
        immutable ulong h = hashes[idx];
        immutable ulong off = cast(ulong) cursor;
        immutable ulong packedSz = cast(ulong) payloads[idx].length;
        immutable ulong rawSz = cast(ulong) inp.data.length;

        immutable size_t tocOff = HEADER_SIZE + idx * ENTRY_SIZE;
        writeU64LE(pak[tocOff .. tocOff + 8], h);
        writeU64LE(pak[tocOff + 8 .. tocOff + 16], off);
        writeU64LE(pak[tocOff + 16 .. tocOff + 24], packedSz);
        writeU64LE(pak[tocOff + 24 .. tocOff + 32], rawSz);
        pak[tocOff + 32] = cast(ubyte) methods[idx];
        pak[tocOff + 33 .. tocOff + 40] = 0;

        if (packedSz > 0) {
            pak[cursor .. cursor + cast(size_t) packedSz] = payloads[idx][];
            pakCrypt(pak[cursor .. cursor + cast(size_t) packedSz], key, h, off * 0x9E37_79B9_7F4A_7C15UL);
        }
        cursor += cast(size_t) packedSz;
    }

    immutable size_t tagOff = HEADER_SIZE + count * ENTRY_SIZE;
    writeU64LE(pak[tagOff .. tagOff + TOC_TAG_SIZE], TOC_TAG_VALUE);
    pakCrypt(pak[HEADER_SIZE .. HEADER_SIZE + tocBytesLen], key, TOC_SALT_ID, cast(ulong) tocSeed);

    return pak;
}

/// Decrypt and validate the `GEPK` v2 table of contents.
bool parseAssetPakToc(scope const(ubyte)[] pakBytes, ulong key, out PakEntry[] outEntries) @safe {
    outEntries = null;
    if (pakBytes.length < HEADER_SIZE + TOC_TAG_SIZE) return false;
    if (pakBytes[0 .. 4] != GEPK_MAGIC[]) return false;
    if (readU32LE(pakBytes[4 .. 8]) != GEPK_VERSION) return false;

    immutable uint count = readU32LE(pakBytes[8 .. 12]);
    immutable uint tocSeed = readU32LE(pakBytes[12 .. 16]);

    immutable size_t availForToc = pakBytes.length - HEADER_SIZE - TOC_TAG_SIZE;
    if (cast(size_t) count > availForToc / ENTRY_SIZE) return false;

    immutable size_t tocLen = cast(size_t) count * ENTRY_SIZE + TOC_TAG_SIZE;
    immutable size_t dataStart = HEADER_SIZE + tocLen;

    ubyte[] tocBuf = pakBytes[HEADER_SIZE .. HEADER_SIZE + tocLen].dup;
    pakCrypt(tocBuf, key, TOC_SALT_ID, cast(ulong) tocSeed);

    if (readU64LE(tocBuf[tocLen - TOC_TAG_SIZE .. tocLen]) != TOC_TAG_VALUE) {
        return false;
    }

    PakEntry[] entries = new PakEntry[count];
    foreach (i; 0 .. count) {
        immutable size_t base = i * ENTRY_SIZE;
        PakEntry e;
        e.pathHash = readU64LE(tocBuf[base .. base + 8]);
        e.offset = readU64LE(tocBuf[base + 8 .. base + 16]);
        e.packedSize = readU64LE(tocBuf[base + 16 .. base + 24]);
        e.size = readU64LE(tocBuf[base + 24 .. base + 32]);

        immutable ubyte compByte = tocBuf[base + 32];
        if (compByte > cast(ubyte) PakCompression.zstd) return false;
        foreach (r; tocBuf[base + 33 .. base + 40]) {
            if (r != 0) return false;
        }
        e.compression = cast(PakCompression) compByte;

        if (e.offset < dataStart || e.packedSize > pakBytes.length || e.offset > pakBytes.length - e.packedSize) {
            return false;
        }
        if (e.compression == PakCompression.stored) {
            if (e.packedSize != e.size) return false;
        } else {
            if (e.packedSize == 0 || e.size == 0 || e.size > size_t.max) return false;
        }
        entries[i] = e;
    }

    outEntries = entries;
    return true;
}

private void accountTransientGcBytes(size_t n) @trusted {
    if (n == 0) return;
    for (;;) {
        immutable cur = atomicLoad!(MemoryOrder.acq)(g_pakTransientGcBytes);
        immutable next = cur + n;
        if (next >= PAK_TRANSIENT_RECLAIM_THRESHOLD) {
            if (cas(&g_pakTransientGcBytes, cur, cast(size_t) 0)) {
                gcReclaimToOs();
                return;
            }
        } else {
            if (cas(&g_pakTransientGcBytes, cur, next)) {
                return;
            }
        }
    }
}

private bool decompressPakPayload(
    const ref PakEntry e,
    const(ubyte)[] decrypted,
    out ubyte[] outBytes
) @safe {
    outBytes = null;
    if (e.size > size_t.max) return false;
    immutable long headerSize = zstdContentSize(decrypted);
    if (headerSize < 0 || cast(ulong) headerSize != e.size) return false;

    auto raw = new ubyte[cast(size_t) e.size];
    size_t written = 0;
    if (!zstdDecompress(decrypted, raw, written) || written != raw.length) {
        return false;
    }
    outBytes = raw;
    return true;
}

private bool extractWithEntries(
    scope const(ubyte)[] pakBytes,
    scope const(PakEntry)[] entries,
    ulong key,
    scope const(char)[] path,
    out ubyte[] outBytes
) @safe {
    outBytes = null;
    immutable ulong targetHash = pakPathHash(path);
    foreach (ref e; entries) {
        if (e.pathHash != targetHash) continue;

        immutable size_t off = cast(size_t) e.offset;
        immutable size_t packedSz = cast(size_t) e.packedSize;
        if (packedSz > pakBytes.length || off > pakBytes.length - packedSz) return false;

        ubyte[] dec = pakBytes[off .. off + packedSz].dup;
        if (packedSz > 0) {
            pakCrypt(dec, key, e.pathHash, e.offset * 0x9E37_79B9_7F4A_7C15UL);
        }

        if (e.compression == PakCompression.stored) {
            outBytes = dec;
            return true;
        }

        immutable bool ok = decompressPakPayload(e, dec, outBytes);
        accountTransientGcBytes(dec.length);
        return ok;
    }
    return false;
}

/// Extract, decrypt, and decompress one asset directly from raw `GEPK` v2 bytes.
bool readAssetFromPak(scope const(ubyte)[] pakBytes, ulong key, scope const(char)[] path, out ubyte[] outBytes) @safe {
    outBytes = null;
    PakEntry[] entries;
    if (!parseAssetPakToc(pakBytes, key, entries)) return false;
    return extractWithEntries(pakBytes, entries, key, path, outBytes);
}

/// Return true if `path` exists inside the given `GEPK` buffer for `key`.
bool pakContains(scope const(ubyte)[] pakBytes, ulong key, scope const(char)[] path) @safe {
    PakEntry[] entries;
    if (!parseAssetPakToc(pakBytes, key, entries)) return false;
    immutable ulong targetHash = pakPathHash(path);
    foreach (ref e; entries) {
        if (e.pathHash == targetHash) return true;
    }
    return false;
}

/// Recursively collect all regular files in `inputDir` (sorted deterministically)
/// as pak inputs keyed `pathPrefix/relative/path`.
PakInput[] collectDirectoryPakInputs(string inputDir, string pathPrefix = "") @trusted {
    enforce(exists(inputDir) && isDir(inputDir), "packDirectoryToPak: directory not found: " ~ inputDir);

    immutable string absInputDir = absolutePath(inputDir);
    string[] relPaths;
    foreach (entry; dirEntries(absInputDir, SpanMode.depth)) {
        if (!entry.isFile) continue;
        relPaths ~= normalizePakPath(relativePath(entry.name, absInputDir));
    }
    relPaths.sort();

    immutable string normPrefix = normalizePakPath(pathPrefix);
    PakInput[] inputs = new PakInput[relPaths.length];
    foreach (i, rel; relPaths) {
        immutable string keyPath = normPrefix.length > 0 ? (normPrefix ~ "/" ~ rel) : rel;
        immutable string diskPath = buildPath(absInputDir, rel);
        inputs[i] = PakInput(keyPath, cast(const(ubyte)[]) read(diskPath));
    }
    return inputs;
}

/// Recursively collect all regular files in `inputDir` (sorted deterministically)
/// and pack them into an encrypted `GEPK` v2 container.
ubyte[] packDirectoryToPak(
    string inputDir,
    ulong key,
    string pathPrefix = "",
    uint tocSeed = 0x4745_504BU,
    int compressionLevel = DEFAULT_PAK_COMPRESSION_LEVEL
) @trusted {
    return buildAssetPak(collectDirectoryPakInputs(inputDir, pathPrefix), key, tocSeed, compressionLevel);
}

/// Mount an in-memory `GEPK` asset pack (for example via `import("assets.pak")`).
bool mountAssetPak(const(ubyte)[] pakBytes, ulong key, bool allowDiskFallback = false) @safe {
    PakEntry[] entries;
    if (!parseAssetPakToc(pakBytes, key, entries)) {
        return false;
    }
    () @trusted {
        g_mountedPak.mounted = true;
        g_mountedPak.allowDiskFallback = allowDiskFallback;
        g_mountedPak.key = key;
        g_mountedPak.rawBytes = pakBytes;
        g_mountedPak.entries = entries;
        atomicStore!(MemoryOrder.rel)(g_pakTransientGcBytes, cast(size_t) 0);
    }();
    gcReclaimToOs();
    return true;
}

/// Load a `GEPK` asset pack file from disk and mount it in memory.
bool mountAssetPakFile(string pakPath, ulong key, bool allowDiskFallback = false) @trusted {
    if (!exists(pakPath) || !isFile(pakPath)) return false;
    auto bytes = cast(const(ubyte)[]) read(pakPath);
    return mountAssetPak(bytes, key, allowDiskFallback);
}

/// Unmount the active asset pack and return to disk loading.
void unmountAssetPak() nothrow @nogc @trusted {
    g_mountedPak.mounted = false;
    g_mountedPak.allowDiskFallback = false;
    g_mountedPak.key = 0;
    g_mountedPak.rawBytes = null;
    g_mountedPak.entries = null;
}

/// Return true if an encrypted `GEPK` asset pack is currently mounted.
bool isAssetPakMounted() nothrow @nogc @trusted {
    return g_mountedPak.mounted;
}

/// Check whether `path` is available in the mounted pak (or on disk when unmounted / fallback allowed).
bool assetExists(scope const(char)[] path) @safe {
    if (path.length == 0) return false;
    bool mounted = false, fallback = false, foundInPak = false;
    immutable ulong targetHash = pakPathHash(path);
    () @trusted {
        mounted = g_mountedPak.mounted;
        fallback = g_mountedPak.allowDiskFallback;
        if (mounted) {
            foreach (ref e; g_mountedPak.entries) {
                if (e.pathHash == targetHash) { foundInPak = true; break; }
            }
        }
    }();
    if (mounted) {
        if (foundInPak) return true;
        if (!fallback) return false;
    }
    return () @trusted { return exists(path); }();
}

/// Read an asset into `outBytes` from the mounted pak (decrypting and decompressing on demand)
/// or from disk when unmounted / `allowDiskFallback` is enabled.
bool readAssetBytes(scope const(char)[] path, out ubyte[] outBytes) @safe {
    outBytes = null;
    if (path.length == 0) return false;
    bool mounted = false, fallback = false, foundInPak = false;
    () @trusted {
        mounted = g_mountedPak.mounted;
        fallback = g_mountedPak.allowDiskFallback;
        if (mounted) {
            foundInPak = extractWithEntries(
                g_mountedPak.rawBytes, g_mountedPak.entries, g_mountedPak.key, path, outBytes);
        }
    }();
    if (foundInPak) return true;
    if (mounted && !fallback) return false;
    return () @trusted {
        if (!exists(path) || isDir(path)) return false;
        outBytes = cast(ubyte[]) read(path);
        return true;
    }();
}

/// Outcome of `readMountedAssetNoGc`.
enum PakReadResult : ubyte {
    /// No pak is mounted, or the asset is absent and disk fallback is allowed: the caller should read from disk.
    useDisk,
    /// The asset was found; `outPtr`/`outLen` hold a malloc'd, decrypted/decompressed copy owned by the caller (`free`).
    found,
    /// A pak is mounted without disk fallback and does not contain the asset.
    missing,
}

/// `@nogc` variant of `readAssetBytes` for worker threads excluded from the GC (the chunk streamer).
/// Reads the already-parsed mounted TOC (read-only) and returns a `malloc`'d decrypted/decompressed copy.
/// Do not unmount the pak while workers may be reading.
PakReadResult readMountedAssetNoGc(scope const(char)[] path, out ubyte* outPtr, out size_t outLen) nothrow @nogc @trusted {
    import core.stdc.stdlib : free, malloc;

    outPtr = null;
    outLen = 0;
    if (!g_mountedPak.mounted) return PakReadResult.useDisk;

    if (path.length > 0) {
        immutable ulong h = pakPathHash(path);
        foreach (ref e; g_mountedPak.entries) {
            if (e.pathHash != h) continue;

            immutable size_t off = cast(size_t) e.offset;
            immutable size_t packedSz = cast(size_t) e.packedSize;
            immutable size_t rawSz = cast(size_t) e.size;
            if (packedSz == 0 || rawSz == 0 || packedSz > g_mountedPak.rawBytes.length
                || off > g_mountedPak.rawBytes.length - packedSz)
                return PakReadResult.missing;

            if (e.compression == PakCompression.stored) {
                auto buf = cast(ubyte*) malloc(packedSz);
                if (buf is null) return PakReadResult.missing;
                buf[0 .. packedSz] = g_mountedPak.rawBytes[off .. off + packedSz];
                pakCrypt(buf[0 .. packedSz], g_mountedPak.key, e.pathHash, e.offset * 0x9E37_79B9_7F4A_7C15UL);
                outPtr = buf;
                outLen = packedSz;
                return PakReadResult.found;
            }

            auto tmp = cast(ubyte*) malloc(packedSz);
            if (tmp is null) return PakReadResult.missing;
            scope (exit) free(tmp);

            tmp[0 .. packedSz] = g_mountedPak.rawBytes[off .. off + packedSz];
            pakCrypt(tmp[0 .. packedSz], g_mountedPak.key, e.pathHash, e.offset * 0x9E37_79B9_7F4A_7C15UL);

            immutable long headerSize = zstdContentSize(tmp[0 .. packedSz]);
            if (headerSize < 0 || cast(size_t) headerSize != rawSz) {
                return PakReadResult.missing;
            }

            auto outBuf = cast(ubyte*) malloc(rawSz);
            if (outBuf is null) return PakReadResult.missing;

            size_t written = 0;
            if (!zstdDecompress(tmp[0 .. packedSz], outBuf[0 .. rawSz], written) || written != rawSz) {
                free(outBuf);
                return PakReadResult.missing;
            }

            outPtr = outBuf;
            outLen = rawSz;
            return PakReadResult.found;
        }
    }
    return g_mountedPak.allowDiskFallback ? PakReadResult.useDisk : PakReadResult.missing;
}
