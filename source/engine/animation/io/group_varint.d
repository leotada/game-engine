// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/base/encode/group_varint.cc @ 744eb9d
/// Group-varint (GV4) decoding: 4 `u32` values share one prefix byte holding 2 bits per value
/// (`byte count - 1`), followed by the values in little-endian order with that many bytes.
///
/// Upstream loads 4 bytes per value regardless of its width and relies on buffer padding. This
/// decoder reads exactly `k + 1` bytes per value, so it never reads past the input.
module engine.animation.io.group_varint;

@safe pure nothrow @nogc:

/// Decodes `output.length` values (a multiple of 4) from `input`. Returns the number of input
/// bytes consumed, or `size_t.max` if the input is too short.
size_t decodeGV4Stream(const(ubyte)[] input, uint[] output) {
    assert(output.length % 4 == 0);
    size_t pos = 0;
    for (size_t g = 0; g < output.length; g += 4) {
        if (pos >= input.length) return size_t.max;
        immutable prefix = input[pos++];
        foreach (i; 0 .. 4) {
            immutable n = ((prefix >> (2 * i)) & 3) + 1;
            if (input.length - pos < n) return size_t.max;
            uint v = 0;
            foreach (b; 0 .. n) v |= cast(uint) input[pos + b] << (8 * b);
            pos += n;
            output[g + i] = v;
        }
    }
    return pos;
}

/// Number of bytes minus one needed to store `v` (upstream `internal::tag`).
private ubyte gv4Tag(uint v) {
    return cast(ubyte)((v >= (1u << 24)) + (v >= (1u << 16)) + (v >= (1u << 8)));
}

/// Worst-case encoded size of `count` values (a multiple of 4).
size_t gv4WorstSize(size_t count) {
    return count * 4 + count / 4;
}

/// Encodes `input` (a multiple of 4 values) into `output`, which must hold at least
/// `gv4WorstSize(input.length)` bytes. Returns the number of bytes written.
size_t encodeGV4Stream(const(uint)[] input, ubyte[] output) {
    assert(input.length % 4 == 0);
    assert(output.length >= gv4WorstSize(input.length));
    size_t pos = 0;
    for (size_t g = 0; g < input.length; g += 4) {
        immutable ubyte a = gv4Tag(input[g]), b = gv4Tag(input[g + 1]);
        immutable ubyte c = gv4Tag(input[g + 2]), d = gv4Tag(input[g + 3]);
        output[pos++] = cast(ubyte)((d << 6) | (c << 4) | (b << 2) | a);
        immutable ubyte[4] tags = [a, b, c, d];
        foreach (i, t; tags) {
            immutable v = input[g + i];
            foreach (k; 0 .. t + 1) output[pos + k] = cast(ubyte)(v >> (8 * k));
            pos += t + 1;
        }
    }
    return pos;
}

unittest {
    // Encode/decode round trip on values of every width, including boundaries.
    uint[16] values = [0, 1, 255, 256, 65535, 65536, (1 << 24) - 1, 1 << 24, uint.max, 7, 300, 70000,
                       123456789, 42, 0, 1 << 31];
    ubyte[gv4WorstSize(16)] buf;
    immutable n = encodeGV4Stream(values[], buf[]);
    uint[16] back;
    assert(decodeGV4Stream(buf[0 .. n], back[]) == n);
    assert(back == values);

    // Same bytes as the hand-made decoder fixture below.
    uint[4] four = [0x01, 0x0102, 0x010203, 0x01020304];
    ubyte[gv4WorstSize(4)] enc;
    immutable m = encodeGV4Stream(four[], enc[]);
    assert(enc[0 .. m] == [0b11_10_01_00, 0x01, 0x02, 0x01, 0x03, 0x02, 0x01, 0x04, 0x03, 0x02, 0x01]);
}

unittest {
    // Pseudo-random streams round trip.
    uint seed = 12345;
    foreach (round; 0 .. 50) {
        uint[64] values;
        foreach (ref v; values) {
            seed = seed * 1664525 + 1013904223;
            v = seed >> ((seed >> 27) & 31);
        }
        ubyte[gv4WorstSize(64)] buf;
        immutable n = encodeGV4Stream(values[], buf[]);
        uint[64] back;
        assert(decodeGV4Stream(buf[0 .. n], back[]) == n);
        assert(back == values);
    }
}

unittest {
    // Prefix 0b11_10_01_00: widths 1, 2, 3, 4 bytes.
    static immutable ubyte[] enc =[0b11_10_01_00, 0x01, 0x02, 0x01, 0x03, 0x02, 0x01, 0x04, 0x03, 0x02, 0x01];
    uint[4] out_;
    assert(decodeGV4Stream(enc, out_[]) == enc.length);
    assert(out_ == [0x01, 0x0102, 0x010203, 0x01020304]);
}

unittest {
    // Two groups back to back; only the first group's bytes are consumed per group.
    static immutable ubyte[] enc =[0, 1, 2, 3, 4, 0, 5, 6, 7, 8];
    uint[8] out_;
    assert(decodeGV4Stream(enc, out_[]) == enc.length);
    assert(out_ == [1, 2, 3, 4, 5, 6, 7, 8]);
}

unittest {
    // Truncation at every length is detected, including inside the last value.
    static immutable ubyte[] enc =[0b11_10_01_00, 0x01, 0x02, 0x01, 0x03, 0x02, 0x01, 0x04, 0x03, 0x02, 0x01];
    uint[4] out_;
    foreach (n; 0 .. enc.length) {
        assert(decodeGV4Stream(enc[0 .. n], out_[]) == size_t.max);
    }
}
