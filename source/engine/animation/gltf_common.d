/// Shared glTF/GLB parsing for the animation importers (`gltf_skin`, `offline.gltf_import`):
/// container (JSON or GLB, external and data-URI buffers) and typed accessor reads.
/// Import-time only, GC allowed.
module engine.animation.gltf_common;

import std.json;

@safe:

package(engine.animation):

enum uint CT_BYTE   = 5120;
enum uint CT_UBYTE  = 5121;
enum uint CT_SHORT  = 5122;
enum uint CT_USHORT = 5123;
enum uint CT_UINT   = 5125;
enum uint CT_FLOAT  = 5126;

enum uint GLB_MAGIC      = 0x46546C67;
enum uint GLB_CHUNK_JSON = 0x4E4F534A;
enum uint GLB_CHUNK_BIN  = 0x004E4942;

uint readU32le(scope const(ubyte)[] b, size_t at) pure nothrow @nogc {
    return cast(uint) b[at] | (cast(uint) b[at + 1] << 8)
         | (cast(uint) b[at + 2] << 16) | (cast(uint) b[at + 3] << 24);
}

float readF32le(scope const(ubyte)[] b, size_t at) @trusted pure nothrow @nogc {
    uint bits = readU32le(b, at);
    return *cast(float*) &bits;
}

size_t ctSize(uint ct) pure nothrow @nogc {
    if (ct == CT_BYTE || ct == CT_UBYTE) return 1;
    if (ct == CT_SHORT || ct == CT_USHORT) return 2;
    if (ct == CT_UINT || ct == CT_FLOAT) return 4;
    return 0;
}

float dequantize(scope const(ubyte)[] b, size_t at, uint ct, bool normalized) @trusted pure nothrow @nogc {
    if (ct == CT_FLOAT) return readF32le(b, at);
    int v = 0;
    if (ct == CT_BYTE) v = cast(byte) b[at];
    else if (ct == CT_UBYTE) v = b[at];
    else if (ct == CT_SHORT) v = cast(short)(b[at] | (b[at + 1] << 8));
    else if (ct == CT_USHORT) v = b[at] | (b[at + 1] << 8);
    else if (ct == CT_UINT) v = cast(int) readU32le(b, at);
    if (!normalized) return cast(float) v;
    int bits = (ct == CT_BYTE || ct == CT_UBYTE) ? 8 : 16;
    if (ct == CT_BYTE || ct == CT_SHORT) {
        float f = cast(float) v / cast(float)((1 << (bits - 1)) - 1);
        return f < -1.0f ? -1.0f : f;
    }
    return cast(float) v / cast(float)((1 << bits) - 1);
}

float jsonFloat(ref JSONValue v) @trusted {
    if (v.type == JSONType.float_) return cast(float) v.floating;
    if (v.type == JSONType.integer) return cast(float) v.integer;
    return 0.0f;
}

bool isDataUri(string uri) pure nothrow @nogc {
    return uri.length >= 5 && uri[0 .. 5] == "data:";
}

ubyte[] decodeDataUri(string uri) @trusted {
    import std.base64 : Base64;
    import std.string : indexOf;
    immutable comma = uri.indexOf(',');
    if (comma <= 5) throw new Exception("glTF: malformed data: URI");
    auto header = uri[5 .. comma];
    if (header.length < 7 || header[$ - 7 .. $] != ";base64")
        throw new Exception("glTF: only base64 data: URIs are supported");
    return Base64.decode(uri[comma + 1 .. $]);
}

void parseGltfContainer(const(ubyte)[] bytes, string baseDir,
                                out JSONValue root, out const(ubyte)[][] buffers) @trusted {
    import std.file : read;
    import std.path : buildPath;

    const(ubyte)[] bin;
    string jsonText;
    if (bytes.length >= 12 && readU32le(bytes, 0) == GLB_MAGIC) {
        if (readU32le(bytes, 4) != 2) throw new Exception("GLB: unsupported container version");
        immutable size_t total = readU32le(bytes, 8);
        if (total > bytes.length) throw new Exception("GLB: truncated file");
        size_t at = 12;
        bool haveJson = false;
        while (at + 8 <= total) {
            immutable size_t len = readU32le(bytes, at);
            immutable uint type = readU32le(bytes, at + 4);
            at += 8;
            if (at + len > total) throw new Exception("GLB: chunk out of bounds");
            if (type == GLB_CHUNK_JSON && !haveJson) {
                jsonText = cast(string) bytes[at .. at + len].idup;
                haveJson = true;
            } else if (type == GLB_CHUNK_BIN && bin.length == 0) {
                bin = bytes[at .. at + len];
            }
            at += len;
        }
        if (!haveJson) throw new Exception("GLB: missing JSON chunk");
    } else {
        jsonText = cast(string) bytes.idup;
    }
    root = parseJSON(jsonText);
    if (root.type != JSONType.object) throw new Exception("glTF: root is not a JSON object");

    if ("buffers" in root.object) {
        auto bs = root["buffers"].array;
        buffers.length = bs.length;
        foreach (i, b; bs) {
            if ("uri" !in b.object) {
                if (bin.length == 0) throw new Exception("glTF: buffer without uri needs a GLB BIN chunk");
                buffers[i] = bin;
            } else {
                immutable uri = b["uri"].str;
                if (isDataUri(uri)) {
                    buffers[i] = decodeDataUri(uri);
                } else {
                    immutable bufPath = buildPath(baseDir, uri);
                    version (NoAssetPak) {
                        buffers[i] = cast(const(ubyte)[]) read(bufPath);
                    } else {
                        import std.exception : enforce;
                        import engine.assets.pak : readAssetBytes;
                        ubyte[] bufBytes;
                        enforce(readAssetBytes(bufPath, bufBytes), "glTF: missing external buffer: " ~ bufPath);
                        buffers[i] = bufBytes;
                    }
                }
            }
        }
    }
}

struct AccessorSlice {
    const(ubyte)[] buf;
    size_t offset;
    size_t stride;
    size_t count;
    uint componentType;
    bool normalized;
}

AccessorSlice resolveAccessor(ref JSONValue root, const(ubyte)[][] buffers,
                                      long accIdx, uint expectedComps,
                                      scope const(uint)[] allowedTypes) @trusted {
    auto accessors = root["accessors"].array;
    if (accIdx < 0 || accIdx >= cast(long) accessors.length)
        throw new Exception("glTF: accessor index out of range");
    auto acc = accessors[cast(size_t) accIdx];
    immutable uint ctype = cast(uint) acc["componentType"].integer;
    bool ok = false;
    foreach (a; allowedTypes) if (a == ctype) { ok = true; break; }
    if (!ok) throw new Exception("glTF: unsupported accessor componentType");

    immutable size_t csize = ctSize(ctype);
    if (csize == 0) throw new Exception("glTF: invalid componentType");
    immutable size_t elemBytes = csize * expectedComps;
    immutable size_t count = cast(size_t) acc["count"].integer;
    if ("bufferView" !in acc.object)
        throw new Exception("glTF: accessors without bufferView are unsupported");
    immutable size_t bvIdx = cast(size_t) acc["bufferView"].integer;
    auto bufferViews = root["bufferViews"].array;
    if (bvIdx >= bufferViews.length) throw new Exception("glTF: bufferView index out of range");
    auto bv = bufferViews[bvIdx];
    immutable size_t bufIdx = cast(size_t) bv["buffer"].integer;
    if (bufIdx >= buffers.length) throw new Exception("glTF: buffer index out of range");
    auto buf = buffers[bufIdx];
    immutable size_t bvOff = "byteOffset" in bv.object ? cast(size_t) bv["byteOffset"].integer : 0;
    immutable size_t accOff = "byteOffset" in acc.object ? cast(size_t) acc["byteOffset"].integer : 0;
    immutable size_t stride = "byteStride" in bv.object ? cast(size_t) bv["byteStride"].integer : elemBytes;
    if (stride < elemBytes) throw new Exception("glTF: byteStride smaller than element size");
    immutable size_t totalOff = bvOff + accOff;
    if (count > 0 && totalOff + (count - 1) * stride + elemBytes > buf.length)
        throw new Exception("glTF: accessor out of buffer bounds");

    AccessorSlice s;
    s.buf = buf;
    s.offset = totalOff;
    s.stride = stride;
    s.count = count;
    s.componentType = ctype;
    s.normalized = ("normalized" in acc.object) && acc["normalized"].type == JSONType.true_;
    return s;
}

float[] readAccessorFloats(ref JSONValue root, const(ubyte)[][] buffers,
                                   long accIdx, uint comps) @trusted {
    static immutable uint[5] allowed = [CT_FLOAT, CT_UBYTE, CT_USHORT, CT_BYTE, CT_SHORT];
    auto s = resolveAccessor(root, buffers, accIdx, comps, allowed[]);
    immutable size_t cs = ctSize(s.componentType);
    auto dst = new float[s.count * comps];
    foreach (i; 0 .. s.count) {
        size_t at = s.offset + i * s.stride;
        foreach (c; 0 .. comps)
            dst[i * comps + c] = dequantize(s.buf, at + c * cs, s.componentType, s.normalized);
    }
    return dst;
}

ushort[] readAccessorJoints4(ref JSONValue root, const(ubyte)[][] buffers,
                                     long accIdx, size_t jointCount, out size_t count) @trusted {
    static immutable uint[2] allowed = [CT_UBYTE, CT_USHORT];
    auto s = resolveAccessor(root, buffers, accIdx, 4, allowed[]);
    count = s.count;
    immutable size_t cs = ctSize(s.componentType);
    auto dst = new ushort[s.count * 4];
    foreach (i; 0 .. s.count) {
        size_t at = s.offset + i * s.stride;
        foreach (c; 0 .. 4) {
            immutable size_t p = at + c * cs;
            immutable ushort j = cs == 2
                ? cast(ushort)(s.buf[p] | (s.buf[p + 1] << 8))
                : s.buf[p];
            if (j >= jointCount) throw new Exception("glTF: vertex joint index out of range");
            dst[i * 4 + c] = j;
        }
    }
    return dst;
}

uint[] readAccessorIndices(ref JSONValue root, const(ubyte)[][] buffers, long accIdx) @trusted {
    static immutable uint[3] allowed = [CT_UBYTE, CT_USHORT, CT_UINT];
    auto s = resolveAccessor(root, buffers, accIdx, 1, allowed[]);
    auto dst = new uint[s.count];
    foreach (i; 0 .. s.count) {
        size_t at = s.offset + i * s.stride;
        if (s.componentType == CT_UINT) dst[i] = readU32le(s.buf, at);
        else if (s.componentType == CT_USHORT) dst[i] = cast(uint)(s.buf[at] | (s.buf[at + 1] << 8));
        else dst[i] = s.buf[at];
    }
    return dst;
}
