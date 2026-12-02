// Ported from ozz-animation (MIT), (c) Guillaume Blanc,
// src/animation/offline/animation_builder.cc @ 744eb9d
/// Builds a runtime `Animation` from a `RawAnimation`: adds the first/last keys each track needs,
/// fixes up quaternion signs, sorts all keys for cache-friendly sampling, compresses values
/// (half floats, smallest-three quaternions) and builds the iframe seek snapshots. Output is
/// byte-identical to upstream (see plan §15). Import-time only.
module engine.animation.offline.animation_builder;

import engine.animation.clip;
import engine.animation.io.group_varint : encodeGV4Stream, gv4WorstSize;
import engine.animation.keyframe;
import engine.animation.math.half : floatToHalf;
import engine.animation.math.scalar : Quat, Vec3;
import engine.animation.offline.fmath : sqrtf;
import engine.animation.offline.raw_animation;

@safe:

/// Builds `animation` from `raw`. `iframeInterval` (seconds, upstream
/// `AnimationBuilder::iframe_interval`) controls seek snapshots: `0` disables them. Returns false
/// if `raw` is invalid or exceeds the runtime format limits.
bool buildAnimation(ref const RawAnimation raw, float iframeInterval, out Animation animation) pure nothrow {
    if (!raw.validate()) return false;

    immutable float duration = raw.duration;
    immutable float invDuration = 1.0f / raw.duration;
    immutable ushort numTracks = cast(ushort) raw.numTracks;
    immutable ushort numSoaTracks = cast(ushort)((numTracks + 3) & ~3); // upstream Align(n, 4)

    SortingKey!TranslationKey[] translations;
    SortingKey!RotationKey[] rotations;
    SortingKey!ScaleKey[] scales;
    ushort i = 0;
    for (; i < numTracks; ++i) {
        copyRaw(raw.tracks[i].translations, i, duration, translations);
        copyRaw(raw.tracks[i].rotations, i, duration, rotations);
        copyRaw(raw.tracks[i].scales, i, duration, scales);
    }
    for (; i < numSoaTracks; ++i) {
        pushBackIdentityKey!TranslationKey(i, 0.0f, translations);
        pushBackIdentityKey!TranslationKey(i, duration, translations);
        pushBackIdentityKey!RotationKey(i, 0.0f, rotations);
        pushBackIdentityKey!RotationKey(i, duration, rotations);
        pushBackIdentityKey!ScaleKey(i, 0.0f, scales);
        pushBackIdentityKey!ScaleKey(i, duration, scales);
    }

    fixupQuaternions(rotations);

    sortKeys!lerpTranslation(translations, numSoaTracks);
    sortKeys!lerpRotation(rotations, numSoaTracks);
    sortKeys!lerpScale(scales, numSoaTracks);

    const timepoints = buildTimePoints(translations, rotations, scales);
    if (timepoints.length > ushort.max) return false;

    Animation a;
    a.duration = duration;
    a.numTracks = numTracks;
    a.name = raw.name;
    a.translationsCtrl = buildIFrames(translations, numSoaTracks, iframeInterval, duration);
    a.rotationsCtrl = buildIFrames(rotations, numSoaTracks, iframeInterval, duration);
    a.scalesCtrl = buildIFrames(scales, numSoaTracks, iframeInterval, duration);

    a.translations = new Float3Key[translations.length];
    compress!compressFloat3(timepoints, translations, numSoaTracks, a.translations, a.translationsCtrl);
    a.rotations = new QuaternionKey[rotations.length];
    compress!compressQuaternion(timepoints, rotations, numSoaTracks, a.rotations, a.rotationsCtrl);
    a.scales = new Float3Key[scales.length];
    compress!compressFloat3(timepoints, scales, numSoaTracks, a.scales, a.scalesCtrl);

    a.timepoints = new float[timepoints.length];
    foreach (k, t; timepoints) a.timepoints[k] = t * invDuration;

    a.uid = newAnimationUid();
    animation = a;
    return true;
}

package(engine.animation.offline):

struct SortingKey(K) {
    ushort track;
    float prevKeyTime = 0;
    K key;
}

// Keyframe ordering: by previous key time, then track. A strict total order (a track's keys
// have distinct previous times), so any correct sort gives upstream's `std::sort` result.
bool sortingKeyLess(K)(ref const SortingKey!K l, ref const SortingKey!K r) pure nothrow @nogc {
    immutable float diff = l.prevKeyTime - r.prevKeyTime;
    return diff < 0.0f || (diff == 0.0f && l.track < r.track);
}

Vec3 lerpTranslation(Vec3 a, Vec3 b, float alpha) pure nothrow @nogc { return lerp3(a, b, alpha); }
Vec3 lerpScale(Vec3 a, Vec3 b, float alpha) pure nothrow @nogc { return lerp3(a, b, alpha); }

/// Upstream `LerpRotation`: shortest-path normalized lerp.
Quat lerpRotation(Quat a, Quat b, float alpha) pure nothrow @nogc {
    immutable float dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    return nlerp(a, dot < 0.0f ? Quat(-b.x, -b.y, -b.z, -b.w) : b, alpha);
}

/// Upstream scalar `math::Lerp` for `Float3`.
Vec3 lerp3(Vec3 a, Vec3 b, float alpha) pure nothrow @nogc {
    return Vec3((b.x - a.x) * alpha + a.x, (b.y - a.y) * alpha + a.y, (b.z - a.z) * alpha + a.z);
}

/// Upstream scalar `math::NLerp` for quaternions.
Quat nlerp(Quat a, Quat b, float alpha) pure nothrow @nogc {
    immutable float x = (b.x - a.x) * alpha + a.x;
    immutable float y = (b.y - a.y) * alpha + a.y;
    immutable float z = (b.z - a.z) * alpha + a.z;
    immutable float w = (b.w - a.w) * alpha + a.w;
    immutable float sqLen = x * x + y * y + z * z + w * w;
    immutable float inv = 1.0f / sqrtf(sqLen);
    return Quat(x * inv, y * inv, z * inv, w * inv);
}

/// Upstream scalar `NormalizeSafe(Quaternion, safer)`.
Quat normalizeSafe(Quat q, Quat safer) pure nothrow @nogc {
    immutable float sqLen = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    if (sqLen == 0) return safer;
    immutable float inv = 1.0f / sqrtf(sqLen);
    return Quat(q.x * inv, q.y * inv, q.z * inv, q.w * inv);
}

private:

void pushBackIdentityKey(K)(ushort track, float time, ref SortingKey!K[] dest) pure nothrow {
    float prevTime = -1.0f;
    if (dest.length > 0 && dest[$ - 1].track == track) prevTime = dest[$ - 1].key.time;
    dest ~= SortingKey!K(track, prevTime, K(time, K.identity()));
}

// Copies a raw track, adding keys at t = 0 and t = duration when missing.
void copyRaw(K)(const(K)[] src, ushort track, float duration, ref SortingKey!K[] dest) pure nothrow {
    if (src.length == 0) {
        pushBackIdentityKey!K(track, 0.0f, dest);
        pushBackIdentityKey!K(track, duration, dest);
    } else if (src.length == 1) {
        dest ~= SortingKey!K(track, -1.0f, K(0.0f, src[0].value));
        dest ~= SortingKey!K(track, 0.0f, K(duration, src[0].value));
    } else {
        float prevTime = -1.0f;
        if (src[0].time != 0.0f) {
            dest ~= SortingKey!K(track, prevTime, K(0.0f, src[0].value));
            prevTime = 0.0f;
        }
        foreach (ref k; src) {
            dest ~= SortingKey!K(track, prevTime, K(k.time, k.value));
            prevTime = k.time;
        }
        if (src[$ - 1].time - duration != 0.0f) {
            dest ~= SortingKey!K(track, prevTime, K(duration, src[$ - 1].value));
        }
    }
}

// Normalizes quaternions and flips successive opposite ones so nlerp takes the shortest path.
// Keys are still grouped per track at this point.
void fixupQuaternions(SortingKey!RotationKey[] keys) pure nothrow @nogc {
    size_t track = size_t.max;
    foreach (k, ref src; keys) {
        Quat n = normalizeSafe(src.key.value, Quat(0, 0, 0, 1));
        if (track != src.track) {
            if (n.w < 0.0f) n = Quat(-n.x, -n.y, -n.z, -n.w);
        } else {
            immutable p = keys[k - 1].key.value;
            immutable float dot = p.x * n.x + p.y * n.y + p.z * n.z + p.w * n.w;
            if (dot < 0.0f) n = Quat(-n.x, -n.y, -n.z, -n.w);
        }
        src.key.value = n;
        track = src.track;
    }
}

void sortKeys(alias lerp, K)(ref SortingKey!K[] keys, size_t numTracks) pure nothrow {
    import std.algorithm.sorting : sort;

    sort!(sortingKeyLess!K)(keys);

    // A key's distance to the previous key of its track must fit kMaxPreviousOffset; otherwise a
    // key is injected halfway between the track's last two keys and the order rebuilt.
    auto previouses = new int[2][](numTracks);
    for (bool loop = true; loop;) {
        loop = false;
        foreach (ref p; previouses) p = [-1, -1];
        foreach (k; 0 .. keys.length) {
            immutable track = keys[k].track;
            auto previous = &previouses[track];
            if ((*previous)[0] != -1 && k - (*previous)[0] > kMaxPreviousOffset) {
                auto last = keys[(*previous)[0]];
                const penultimate = keys[(*previous)[1]];
                immutable insert = SortingKey!K(cast(ushort) track, penultimate.key.time,
                    K((penultimate.key.time + last.key.time) * 0.5f,
                      lerp(penultimate.key.value, last.key.value, 0.5f)));
                keys = keys[0 .. (*previous)[0]] ~ keys[(*previous)[0] + 1 .. $];
                last.prevKeyTime = insert.key.time;
                keys ~= insert;
                keys ~= last;
                // Upstream merges the two new keys in place; with a total order a full sort
                // gives the same sequence.
                sort!(sortingKeyLess!K)(keys);
                loop = true;
                break;
            }
            (*previous)[1] = (*previous)[0];
            (*previous)[0] = cast(int) k;
        }
    }
}

float[] buildTimePoints(const(SortingKey!TranslationKey)[] t, const(SortingKey!RotationKey)[] r,
                        const(SortingKey!ScaleKey)[] s) pure nothrow {
    import std.algorithm.iteration : uniq;
    import std.algorithm.sorting : sort;
    import std.array : array;

    float[] times;
    times.reserve(t.length + r.length + s.length);
    foreach (ref k; t) times ~= k.key.time;
    foreach (ref k; r) times ~= k.key.time;
    foreach (ref k; s) times ~= k.key.time;
    sort(times);
    return times.uniq.array;
}

ushort timePointToIndex(const(float)[] timepoints, float time) pure nothrow @nogc {
    // std::lower_bound.
    size_t lo = 0, hi = timepoints.length;
    while (lo < hi) {
        immutable mid = lo + (hi - lo) / 2;
        if (timepoints[mid] < time) lo = mid + 1;
        else hi = mid;
    }
    assert(lo < timepoints.length && timepoints[lo] == time);
    return cast(ushort) lo;
}

void compress(alias compressor, K, D)(const(float)[] timepoints, const(SortingKey!K)[] src, size_t numTracks,
                                      D[] dest, ref KeyframesCtrl ctrl) pure nothrow {
    ctrl.ratios = new ushort[src.length];
    ctrl.previouses = new ushort[src.length];
    auto previouses = new ptrdiff_t[numTracks];
    previouses[] = -1;
    foreach (k, ref key; src) {
        ctrl.ratios[k] = timePointToIndex(timepoints, key.key.time);
        immutable ptrdiff_t prev = previouses[key.track];
        immutable ptrdiff_t diff = prev >= 0 ? cast(ptrdiff_t) k - prev : 0;
        assert(diff < kMaxPreviousOffset);
        ctrl.previouses[k] = cast(ushort) diff;
        compressor(key.key.value, dest[k]);
        previouses[key.track] = cast(ptrdiff_t) k;
    }
}

void compressFloat3(Vec3 v, out Float3Key key) pure nothrow @nogc {
    key.values[0] = floatToHalf(v.x);
    key.values[1] = floatToHalf(v.y);
    key.values[2] = floatToHalf(v.z);
}

float fromBits(uint u) pure nothrow @nogc @trusted {
    return *cast(float*) &u;
}

// Smallest-three quaternion compression: the largest component is dropped (rebuilt from the
// unit norm), the 3 others, within [-sqrt(2)/2, sqrt(2)/2], are quantized on 15 bits.
void compressQuaternion(Quat q, out QuaternionKey key) pure nothrow @nogc {
    immutable float[4] quat = [q.x, q.y, q.z, q.w];
    // std::max_element with |a| < |b|: the first largest component.
    int largest = 0;
    foreach (c; 1 .. 4) {
        if (absf(quat[largest]) < absf(quat[c])) largest = c;
    }
    // Upstream constants, as float bit patterns so no compile-time folding can change them:
    // kScale = QuaternionKey.kfScale / kSqrt2, kOffset = -kSqrt2_2.
    immutable float kScale = fromBits(0x46b50389);
    immutable float kOffset = -fromBits(0x3f3504f3);
    static immutable int[3][4] kMapping = [[1, 2, 3], [0, 2, 3], [0, 1, 3], [0, 1, 2]];
    int[3] cpnt;
    foreach (c; 0 .. 3) {
        immutable float scaled = (quat[kMapping[largest][c]] - kOffset) * kScale + 0.5f;
        immutable int v = cast(int) scaled;
        cpnt[c] = v < QuaternionKey.kiScale ? v : QuaternionKey.kiScale;
    }
    pack(largest, quat[largest] < 0.0f, cpnt, key);
}

float absf(float v) pure nothrow @nogc { return v < 0 ? -v : v; }

KeyframesCtrl buildIFrames(K)(const(SortingKey!K)[] src, size_t numSoaTracks, float interval, float duration) pure nothrow {
    KeyframesCtrl c;
    c.iframeInterval = 1.0f;
    if (numSoaTracks == 0 || interval <= 0.0f) return c;

    immutable float q = duration / interval;
    immutable size_t divs = cast(size_t)(q > 1.0f ? q : 1.0f);
    foreach (i; 0 .. divs) {
        immutable float time = duration * cast(float)(i + 1) / cast(float) divs;
        size_t last;
        const entries = buildIFrame(src, time, numSoaTracks, last);
        // No iframe for the first set of keyframes, nor when no key was added since the last one.
        if (last <= numSoaTracks * 2 - 1) continue;
        if (c.iframeDesc.length > 0 && last <= c.iframeDesc[$ - 1]) continue;
        c.iframeDesc ~= cast(uint) c.iframeEntries.length;
        c.iframeDesc ~= cast(uint) last;
        c.iframeEntries ~= entries;
    }
    immutable actualIntervals = c.iframeDesc.length / 2;
    c.iframeInterval = c.iframeEntries.length == 0 ? 1.0f : 1.0f / cast(float) actualIntervals;
    return c;
}

// Snapshot of the sampling cache at `time`: the last key index of every track, GV4-encoded.
ubyte[] buildIFrame(K)(const(SortingKey!K)[] src, float time, size_t numSoaTracks, out size_t last) pure nothrow {
    auto entries = new uint[numSoaTracks];
    for (size_t i = 0; i < src.length && src[i].prevKeyTime <= time; ++i) {
        entries[src[i].track] = cast(uint) i;
        last = i;
    }
    auto buffer = new ubyte[gv4WorstSize(entries.length)];
    immutable n = encodeGV4Stream(entries, buffer);
    return buffer[0 .. n];
}

unittest {
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.testing : loadFixture, readRawCase;

    foreach (name; ["an_basic", "an_pinned", "an_empty", "an_single", "an_many", "an_iframe",
                    "an_iframe_long", "an_iframe_big"]) {
        auto c = readRawCase("offline/synthetic/" ~ name ~ ".raw");
        Animation a;
        assert(buildAnimation(c.animation, c.params[0], a), name);
        OutputArchive o;
        saveAnimation(o, a);
        assert(o.data == loadFixture("offline/synthetic/" ~ name ~ ".ozz"), name);
    }
}

unittest {
    // The built clip samples back to its raw keys (within half-float precision).
    import engine.animation.io.archive : InputArchive;
    import engine.animation.io.archive_writer : OutputArchive;
    import engine.animation.math.soa : SoaTransform;
    import engine.animation.sampling;
    import engine.animation.testing : near, readRawCase;

    auto c = readRawCase("offline/synthetic/an_pinned.raw");
    Animation a;
    assert(buildAnimation(c.animation, 0, a));
    // Round trip through the archive so the loader's validation also runs.
    OutputArchive o;
    saveAnimation(o, a);
    auto ar = InputArchive(o.data);
    Animation loaded;
    assert(loadAnimation(ar, loaded), ar.error);

    SamplingContext ctx;
    ctx.resize(loaded.numTracks);
    auto locals = new SoaTransform[loaded.numSoaTracks];
    foreach (track, ref t; c.animation.tracks) {
        foreach (ref k; t.translations) {
            SamplingJob job;
            job.animation = &loaded;
            job.context = &ctx;
            job.ratio = k.time / c.animation.duration;
            job.output = locals;
            assert(job.run());
            immutable s = track / 4, lane = track % 4;
            assert(near(locals[s].translation.x[lane], k.value.x, 2e-3f));
            assert(near(locals[s].translation.z[lane], k.value.z, 2e-3f));
        }
    }
}

unittest {
    // Invalid input is rejected.
    RawAnimation raw;
    raw.duration = -1;
    Animation a;
    assert(!buildAnimation(raw, 0, a));
}
