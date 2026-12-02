// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/base/io/archive.cc + include/ozz/base/io/archive.h @ 744eb9d (OArchive)
/// Output archive: the write side of `InputArchive`, used by the offline pipeline at import time.
///
/// Always writes little-endian (endianness byte `1`), which is what upstream produces on every
/// supported platform with the default `native` mode. Never used in the frame path.
module engine.animation.io.archive_writer;

@safe:

struct OutputArchive {
    @safe pure nothrow:

    private ubyte[] data_;

    private void start() {
        if (data_.length == 0) data_ ~= 1; // little-endian
    }

    /// Writes an object header: tag (including its terminating NUL, e.g. `"ozz-skeleton\0"`)
    /// followed by the `u32` version.
    void beginObject(string tag, uint version_) {
        start();
        data_ ~= cast(const(ubyte)[]) tag;
        write!uint(version_);
    }

    /// Writes one primitive (`ubyte`, `ushort`, `short`, `uint`, `int`, `float`) little-endian.
    void write(T)(T value) {
        start();
        static if (is(T == float)) {
            union Bits {
                float f;
                uint u;
            }
            Bits b = {f: value};
            immutable uint v = b.u;
        } else {
            immutable uint v = cast(uint) value;
        }
        foreach (i; 0 .. T.sizeof) data_ ~= cast(ubyte)(v >> (8 * i));
    }

    /// Writes consecutive primitives (no count prefix, like upstream `MakeArray`).
    void writeArray(T)(scope const(T)[] values) {
        foreach (v; values) write!T(v);
    }

    void writeBytes(scope const(ubyte)[] bytes) {
        start();
        data_ ~= bytes;
    }

    /// The archive bytes so far (just the endianness byte if nothing was written).
    const(ubyte)[] data() {
        start();
        return data_;
    }
}

unittest {
    import engine.animation.io.archive : InputArchive;

    OutputArchive o;
    o.beginObject("ab\0", 2);
    o.write!ushort(0x1234);
    o.write!short(-1);
    o.write!int(-2);
    o.write!float(1.0f);
    ushort[3] arr = [1, 2, 3];
    o.writeArray(arr[]);
    o.writeBytes([9, 8]);
    assert(o.data[0 .. 8] == [1, 'a', 'b', 0, 2, 0, 0, 0]);

    auto a = InputArchive(o.data);
    uint ver;
    assert(a.beginObject("ab\0", ver) && ver == 2);
    assert(a.read!ushort() == 0x1234);
    assert(a.read!short() == -1);
    assert(a.read!int() == -2);
    assert(a.read!float() == 1.0f);
    ushort[3] back;
    assert(a.readArray(back[]) && back == arr);
    assert(a.read!ubyte() == 9 && a.read!ubyte() == 8);
    assert(a.empty && a.ok);

    OutputArchive empty;
    assert(empty.data == [1]);
}
