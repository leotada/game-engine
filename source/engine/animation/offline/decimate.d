// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/decimate.h @ 744eb9d
/// Ramer-Douglas-Peucker keyframe decimation shared by the animation and track optimizers.
module engine.animation.offline.decimate;

@safe:

/// Keeps the keys of `src` needed to stay within `tolerance` of the original curve, then drops
/// trailing keys equal (within tolerance) to their predecessor, or to identity for the last one.
///
/// `Adapter` provides `bool decimable(ref const K)`, `K lerp(ref const K left, ref const K right,
/// ref const K reference)`, `float distance(V a, V b)` and `static V identity()`.
K[] decimate(K, Adapter)(const(K)[] src, ref const Adapter adapter, float tolerance) pure nothrow {
    K[] output;
    if (src.length < 2) {
        output = src.dup;
    } else {
        static struct Segment {
            size_t first, second;
        }
        Segment[] segments; // used as a stack
        auto included = new bool[src.length];
        segments ~= Segment(0, src.length - 1);
        included[0] = true;
        included[$ - 1] = true;

        while (segments.length > 0) {
            immutable segment = segments[$ - 1];
            segments = segments[0 .. $ - 1];

            float max = -1.0f;
            size_t candidate = segment.first;
            const left = src[segment.first];
            const right = src[segment.second];
            foreach (i; segment.first + 1 .. segment.second) {
                const test = src[i];
                if (!adapter.decimable(test)) {
                    candidate = i;
                    break;
                }
                immutable float distance = adapter.distance(adapter.lerp(left, right, test).value, test.value);
                if (distance > tolerance && distance > max) {
                    max = distance;
                    candidate = i;
                }
            }

            if (candidate != segment.first) {
                included[candidate] = true;
                if (candidate - segment.first > 1) segments ~= Segment(segment.first, candidate);
                if (segment.second - candidate > 1) segments ~= Segment(candidate, segment.second);
            }
        }
        foreach (i, ref k; src) {
            if (included[i]) output ~= k;
        }
    }

    while (output.length > 0) {
        immutable lastKey = output.length == 1;
        const back = output[$ - 1];
        if (!lastKey && !adapter.decimable(back)) break;
        const penultimate = lastKey ? Adapter.identity() : output[$ - 2].value;
        if (adapter.distance(penultimate, back.value) > tolerance) break;
        output = output[0 .. $ - 1];
    }
    return output;
}

unittest {
    static struct K {
        float time;
        float value;
    }
    static struct Lin {
        bool decimable(ref const K) const pure nothrow @nogc { return true; }
        K lerp(ref const K l, ref const K r, ref const K ref_) const pure nothrow @nogc {
            immutable a = (ref_.time - l.time) / (r.time - l.time);
            return K(ref_.time, (r.value - l.value) * a + l.value);
        }
        float distance(float a, float b) const pure nothrow @nogc { return a > b ? a - b : b - a; }
        static float identity() pure nothrow @nogc { return 0; }
    }
    Lin lin;
    // A straight line collapses to its end points; a peak is kept.
    immutable K[] line = [K(0, 0), K(1, 1), K(2, 2), K(3, 3)];
    assert(decimate(line, lin, 0.01f) == [K(0, 0), K(3, 3)]);
    immutable K[] peak = [K(0, 0), K(1, 5), K(2, 0)];
    assert(decimate(peak, lin, 0.01f) == peak);
    // Constant identity tracks vanish entirely.
    immutable K[] zero = [K(0, 0), K(1, 0), K(2, 0)];
    assert(decimate(zero, lin, 0.01f).length == 0);
}
