/// Native frame profiler: hierarchical CPU zones, GPU pass timings and external samples.
///
/// One profiler per thread (module state, thread-local). Off by default: a disabled zone costs
/// one branch. Enable it once, outside the frame loop:
///
/// ---
/// enableProfiler(true);
/// // in engine or game code:
/// {
///     auto z = profileZone!"scene.end"();     // closes at scope exit
///     ...
/// }
/// profileSample!"physics.solve"(ms);        // external measurement, child of the open zone
/// // App.endFrame calls profilerEndFrame(); GpuProfiler feeds the "gpu.*" zones.
/// auto rows = profilerReport();             // tree-ordered stats (allocates; not per frame)
/// ---
///
/// Zone names are compile-time strings, so a call site resolves its id once (a TLS static per
/// template instance) and never allocates. A zone's parent is the zone open when it is first
/// seen. Statistics: mean per frame (frames where it did not run count as 0), p50/p95/p99 over
/// the last `PROFILE_HISTORY` frames, max, and calls per frame. `startProfilerTrace` records
/// individual events for a Chrome Trace Event JSON (open in https://ui.perfetto.dev).
///
/// Worker threads: a thread that calls `registerProfilerThread("name")` (the `JobQueue` workers
/// do it) records its zones into a lock-free ring of its own. `profilerEndFrame` on the frame
/// thread drains every ring: each zone becomes a `ZoneKind.sample` row named `"<thread>.<zone>"`
/// in the report and an event on the thread's own track in the trace.
module engine.devtools.profiler;

import core.atomic : atomicLoad, atomicOp, atomicStore, cas, MemoryOrder;
import core.time : MonoTime, ticksToNSecs;

@safe:

enum ZoneKind : ubyte {
    cpu,    /// wall-clock CPU scope (`profileZone`)
    gpu,    /// GPU timestamps (`engine.gpu.gpu_profiler`), reported a few frames late
    sample, /// value pushed by code (`profileSample`), e.g. Box3D's own step profile
    counter, /// per-frame count pushed by code (`profileCount`); the "ms" fields hold the count
}

enum uint MAX_PROFILE_ZONES = 512;   /// distinct zones
enum uint PROFILE_HISTORY = 600;     /// frames kept per zone for percentiles
enum uint MAX_ZONE_DEPTH = 64;
enum ushort NO_ZONE = ushort.max;
enum size_t MAX_ZONE_NAME = 62;     /// longer names are truncated
enum uint MAX_PROFILER_THREADS = 32; /// worker threads registered at the same time
enum uint MAX_THREAD_ZONES = 128;    /// distinct zones per worker thread
enum uint THREAD_EVENT_CAPACITY = 8192; /// worker events buffered between two drains
enum size_t MAX_THREAD_NAME = 23;

/// One row of `profilerReport()`.
struct ZoneReport {
    char[MAX_ZONE_NAME] nameBuf;
    ubyte nameLen;
    ZoneKind kind;
    ushort id, parent;  /// parent is NO_ZONE for roots
    ubyte depth;
    double meanMs = 0;  /// per frame
    float p50 = 0, p95 = 0, p99 = 0, maxMs = 0;
    double callsPerFrame = 0;
    ulong frames;       /// frames measured since registration (or the last reset)

    const(char)[] name() const return nothrow @nogc { return nameBuf[0 .. nameLen]; }
}

/// One recorded event of the trace (`startProfilerTrace`).
struct ProfileEvent {
    ushort zone;
    ubyte depth;
    ZoneKind kind;
    ubyte thread;        /// 0 = the frame thread, else 1 + worker slot (`registerProfilerThread`)
    long startNs, endNs; /// since the profiler epoch (GPU events are aligned to their frame's submit)
}

private struct ZoneInfo {
    char[MAX_ZONE_NAME] nameBuf;
    ubyte nameLen;
    ZoneKind kind;
    ushort parent;
    ubyte depth;
    ubyte shortStart;   /// worker zones: where the zone's own name starts (after "<thread>.")

    const(char)[] name() const return nothrow @nogc { return nameBuf[0 .. nameLen]; }
    const(char)[] shortName() const return nothrow @nogc { return nameBuf[shortStart .. nameLen]; }
}

// Worker-thread rings. Shared between threads: the worker owns `head`, the names and the event
// slots it writes; the frame thread owns `tail`. `state` hands the slot between them.
private enum SinkState : uint { free, active, retired, claiming, draining }

private struct WorkerEvent {
    ushort zone; /// worker-local zone id
    ubyte depth;
    long startNs, endNs;
}

private struct WorkerZone {
    immutable(char)* ptr; /// compile-time zone name (static data)
    ushort len;
    ushort parent;        /// worker-local id or NO_ZONE
    ubyte depth;
}

private struct ThreadSink {
    shared uint state;
    shared uint gen;
    char[MAX_THREAD_NAME] nameBuf;
    ubyte nameLen;
    WorkerZone[MAX_THREAD_ZONES] zones;
    shared uint zoneCount;
    WorkerEvent* events; /// malloc'd on the first event, kept for the slot's lifetime
    shared ulong head, tail;
    shared uint dropped;
}

private __gshared ThreadSink[MAX_PROFILER_THREADS] sinks;
private shared bool gEnabled;   /// mirror of the frame thread's `enabled`, read by workers
private shared long gEpochTicks; /// MonoTime ticks of the profiler epoch (set once)

private ThreadSink* sinkAt(size_t i) nothrow @nogc @trusted { return &sinks[i]; }

private struct ZoneAccum {
    double frameMs = 0;
    uint frameCalls;
    double totalMs = 0;
    ulong totalCalls;
    ulong frames;
    float maxMs = 0;
    uint histCursor, histFilled;
}

private struct ProfilerState {
    bool enabled;       /// frame thread: profiler on; worker thread: registered
    ThreadSink* sink;   /// set on a registered worker thread
    ulong frameIndex;
    long lastFrameNs = -1;
    ushort frameZone = NO_ZONE;
    ZoneInfo[MAX_PROFILE_ZONES] zones;
    ZoneAccum[MAX_PROFILE_ZONES] acc;
    uint zoneCount;
    float[] history;                  /// MAX_PROFILE_ZONES * PROFILE_HISTORY, allocated on enable
    ushort[MAX_ZONE_DEPTH] stackZone;
    long[MAX_ZONE_DEPTH] stackStart;
    uint stackDepth;
    uint overflow;                    /// zones dropped (table full or nesting too deep)
    ProfileEvent[] trace;
    size_t traceLen;
    bool tracing;
    // Flight recorder: `ringFrames + 1` slots of `ringPerFrame` events (the extra slot is the
    // frame in progress).
    ProfileEvent[] ring;
    uint[] ringCount;
    ulong[] ringFrameIdx;
    long[] ringFrameStart;
    uint ringFrames, ringPerFrame, ringSlot, ringFilled;
    uint ringOverflow;
    bool ringOn;
    // Frame thread: worker-local zone id -> zone id, per worker slot (reset when the slot's
    // generation changes), and the worker names seen in the trace.
    ushort[MAX_THREAD_ZONES][MAX_PROFILER_THREADS] threadZoneMap;
    uint[MAX_PROFILER_THREADS] threadMapGen;
    char[MAX_THREAD_NAME][MAX_PROFILER_THREADS] threadNames;
    ubyte[MAX_PROFILER_THREADS] threadNameLen;
    uint threadDropped;
}

private ProfilerState prof; // thread-local

// ----------------------------------------------------------------------------- control

/// Turn the profiler on/off (from the frame thread). The first enable allocates the history
/// table (~1.2 MB).
void enableProfiler(bool on) {
    if (on && prof.history.length == 0)
        prof.history = new float[MAX_PROFILE_ZONES * PROFILE_HISTORY];
    if (on)
        cas(&gEpochTicks, 0L, MonoTime.currTime.ticks);
    prof.enabled = on;
    atomicStore(gEnabled, on);
}

/// On the frame thread: the profiler is on. On a worker: the thread is registered.
bool profilerEnabled() nothrow @nogc { return prof.enabled; }

/// Frames closed by `profilerEndFrame` so far.
ulong profilerFrameIndex() nothrow @nogc { return prof.frameIndex; }

/// Nanoseconds since the profiler epoch (the clock used by zones and the trace, on every thread).
long profilerNowNs() nothrow @nogc {
    return ticksToNSecs(MonoTime.currTime.ticks - atomicLoad!(MemoryOrder.raw)(gEpochTicks));
}

/// Worker events lost because a worker's ring was full or a worker ran out of zone slots.
uint profilerThreadDropped() nothrow @nogc { return prof.threadDropped; }

// ----------------------------------------------------------------------------- worker threads

/// Register the calling thread (not the frame thread) so its zones reach the frame thread's
/// report and trace under `name` ("jobs.0", "audio", ...). Call once when the thread starts and
/// `unregisterProfilerThread` before it exits. Cheap and allocation-free; returns false when
/// `MAX_PROFILER_THREADS` threads are registered (the thread's zones are then no-ops).
/// `profileSample` is a no-op on worker threads.
bool registerProfilerThread(scope const(char)[] name) nothrow @nogc {
    if (prof.sink !is null)
        return true;
    foreach (i; 0 .. MAX_PROFILER_THREADS) {
        auto s = sinkAt(i);
        if (!cas(&s.state, cast(uint) SinkState.free, cast(uint) SinkState.claiming))
            continue;
        immutable n = name.length < MAX_THREAD_NAME ? name.length : MAX_THREAD_NAME;
        s.nameBuf[0 .. n] = name[0 .. n];
        s.nameLen = cast(ubyte) n;
        atomicStore!(MemoryOrder.raw)(s.zoneCount, 0u);
        atomicStore!(MemoryOrder.raw)(s.head, 0UL);
        atomicStore!(MemoryOrder.raw)(s.tail, 0UL);
        atomicStore!(MemoryOrder.raw)(s.dropped, 0u);
        atomicOp!"+="(s.gen, 1u);
        atomicStore!(MemoryOrder.rel)(s.state, cast(uint) SinkState.active);
        prof.sink = s;
        prof.enabled = true;
        prof.stackDepth = 0;
        return true;
    }
    return false;
}

/// Release the calling worker thread's slot (pending events are still drained by the frame
/// thread while the profiler is on).
void unregisterProfilerThread() nothrow @nogc {
    auto s = prof.sink;
    if (s is null)
        return;
    for (;;) {
        immutable pending = atomicLoad!(MemoryOrder.acq)(s.head) != atomicLoad!(MemoryOrder.acq)(s.tail)
            && atomicLoad(gEnabled);
        if (cas(&s.state, cast(uint) SinkState.active,
                cast(uint)(pending ? SinkState.retired : SinkState.free)))
            break;
        yieldThread(); // the frame thread is draining this slot
    }
    prof.sink = null;
    prof.enabled = false;
}

private void yieldThread() nothrow @nogc @trusted {
    import core.thread : Thread;
    Thread.yield();
}

private ProfileZone workerBegin(ref ushort id, string name) nothrow @nogc {
    if (!atomicLoad!(MemoryOrder.raw)(gEnabled))
        return ProfileZone.init;
    if (id == NO_ZONE)
        id = workerZone(name);
    if (id == NO_ZONE || !beginZone(id))
        return ProfileZone.init;
    return ProfileZone(true);
}

/// Worker-local id of `name` (registered on first use; the worker is the only writer).
private ushort workerZone(string name) nothrow @nogc @trusted {
    auto s = prof.sink;
    immutable n = atomicLoad!(MemoryOrder.raw)(s.zoneCount);
    foreach (i; 0 .. n)
        if (s.zones[i].ptr[0 .. s.zones[i].len] == name)
            return cast(ushort) i;
    if (n >= MAX_THREAD_ZONES) {
        atomicOp!"+="(s.dropped, 1u);
        return NO_ZONE;
    }
    s.zones[n] = WorkerZone(name.ptr, cast(ushort) name.length, currentZone(), cast(ubyte) prof.stackDepth);
    atomicStore!(MemoryOrder.rel)(s.zoneCount, n + 1);
    return cast(ushort) n;
}

private void workerPush(ushort id, ubyte depth, long start, long end) nothrow @nogc @trusted {
    import core.stdc.stdlib : malloc;
    auto s = prof.sink;
    if (s.events is null) {
        s.events = cast(WorkerEvent*) malloc(WorkerEvent.sizeof * THREAD_EVENT_CAPACITY);
        if (s.events is null) {
            atomicOp!"+="(s.dropped, 1u);
            return;
        }
    }
    immutable h = atomicLoad!(MemoryOrder.raw)(s.head);
    if (h - atomicLoad!(MemoryOrder.acq)(s.tail) >= THREAD_EVENT_CAPACITY) {
        atomicOp!"+="(s.dropped, 1u);
        return;
    }
    s.events[h % THREAD_EVENT_CAPACITY] = WorkerEvent(id, depth, start, end);
    atomicStore!(MemoryOrder.rel)(s.head, h + 1);
}

/// Frame thread: move every worker's events into the report and the trace.
private void drainThreads() nothrow @nogc {
    foreach (i; 0 .. MAX_PROFILER_THREADS) {
        auto s = sinkAt(i);
        immutable st = atomicLoad!(MemoryOrder.acq)(s.state);
        if (st != SinkState.active && st != SinkState.retired)
            continue;
        if (!cas(&s.state, st, cast(uint) SinkState.draining))
            continue;
        drainSink(cast(uint) i, s);
        atomicStore!(MemoryOrder.rel)(s.state, cast(uint)(st == SinkState.retired ? SinkState.free : st));
    }
}

private void drainSink(uint slot, ThreadSink* s) nothrow @nogc @trusted {
    immutable gen = atomicLoad!(MemoryOrder.acq)(s.gen);
    if (prof.threadMapGen[slot] != gen) {
        prof.threadMapGen[slot] = gen;
        prof.threadZoneMap[slot][] = NO_ZONE;
        prof.threadNames[slot][0 .. s.nameLen] = s.nameBuf[0 .. s.nameLen];
        prof.threadNameLen[slot] = s.nameLen;
    }
    immutable h = atomicLoad!(MemoryOrder.acq)(s.head);
    immutable t = atomicLoad!(MemoryOrder.raw)(s.tail);
    foreach (k; t .. h) {
        immutable e = s.events[k % THREAD_EVENT_CAPACITY];
        immutable id = mapWorkerZone(slot, s, e.zone);
        if (id == NO_ZONE)
            continue;
        addZoneTime(id, (e.endNs - e.startNs) / 1e6);
        traceEvent(id, e.depth, ZoneKind.cpu, e.startNs, e.endNs, cast(ubyte)(slot + 1));
    }
    atomicStore!(MemoryOrder.rel)(s.tail, h);
    prof.threadDropped += atomicLoad!(MemoryOrder.raw)(s.dropped);
    atomicStore!(MemoryOrder.raw)(s.dropped, 0u);
}

/// Zone id of a worker's zone, registered as `"<thread>.<zone>"` (kind `sample`) on first sight.
private ushort mapWorkerZone(uint slot, ThreadSink* s, ushort local) nothrow @nogc @trusted {
    if (local >= MAX_THREAD_ZONES || local >= atomicLoad!(MemoryOrder.acq)(s.zoneCount))
        return NO_ZONE;
    auto mapped = &prof.threadZoneMap[slot][local];
    if (*mapped != NO_ZONE)
        return *mapped;
    const wz = s.zones[local];
    immutable parent = wz.parent == NO_ZONE ? NO_ZONE : mapWorkerZone(slot, s, wz.parent);
    char[MAX_ZONE_NAME] buf;
    size_t n;
    void put(scope const(char)[] part) nothrow @nogc {
        immutable k = part.length < buf.length - n ? part.length : buf.length - n;
        buf[n .. n + k] = part[0 .. k];
        n += k;
    }
    put(prof.threadNames[slot][0 .. prof.threadNameLen[slot]]);
    put(".");
    immutable shortStart = n;
    put(wz.ptr[0 .. wz.len]);
    immutable id = registerZone(buf[0 .. n], ZoneKind.sample, parent, wz.depth);
    if (id != NO_ZONE)
        prof.zones[id].shortStart = cast(ubyte) shortStart;
    *mapped = id;
    return id;
}

/// Clear the statistics (zone table and ids stay valid), e.g. after a warm-up.
void resetProfilerStats() nothrow @nogc {
    foreach (ref a; prof.acc[0 .. prof.zoneCount])
        a = ZoneAccum.init;
    prof.overflow = 0;
}

/// Zones dropped because the table was full or nesting was too deep.
uint profilerOverflow() nothrow @nogc { return prof.overflow; }

// ----------------------------------------------------------------------------- zones

/// Scoped CPU zone returned by `profileZone`; closes on destruction.
struct ProfileZone {
    private bool active;
    @disable this(this);
    ~this() nothrow @nogc { close(); }

    /// End the zone now (zones must close in LIFO order).
    void close() nothrow @nogc {
        if (active) {
            active = false;
            endZone();
        }
    }
}

/// Open a CPU zone named `name` until the end of the enclosing scope.
ProfileZone profileZone(string name)() nothrow @nogc {
    static ushort id = NO_ZONE;
    if (!prof.enabled)
        return ProfileZone.init;
    if (prof.sink !is null)
        return workerBegin(id, name);
    if (id == NO_ZONE)
        id = registerZone(name, ZoneKind.cpu, currentZone(), cast(ubyte) prof.stackDepth);
    if (id == NO_ZONE || !beginZone(id))
        return ProfileZone.init;
    return ProfileZone(true);
}

/// Report an externally measured duration as a child of the currently open zone.
void profileSample(string name)(double ms) nothrow @nogc {
    static ushort id = NO_ZONE;
    if (!prof.enabled || prof.sink !is null)
        return;
    if (id == NO_ZONE)
        id = registerZone(name, ZoneKind.sample, currentZone(), cast(ubyte) prof.stackDepth);
    if (id != NO_ZONE)
        addZoneTime(id, ms);
}

/// Report a per-frame count (draw calls, bytes uploaded, ...) as a root `ZoneKind.counter` row.
/// Several calls in a frame add up. The report's `meanMs`, percentiles and `maxMs` then hold
/// counts. No-op on worker threads.
void profileCount(string name)(double value) nothrow @nogc {
    static ushort id = NO_ZONE;
    if (!prof.enabled || prof.sink !is null)
        return;
    if (id == NO_ZONE)
        id = registerZone(name, ZoneKind.counter, NO_ZONE, 0);
    if (id != NO_ZONE)
        addZoneTime(id, value);
}

/// Register (or find) a zone. `parent`/`depth` only apply the first time a name is seen.
ushort registerZone(scope const(char)[] name, ZoneKind kind, ushort parent, ubyte depth) nothrow @nogc {
    if (name.length > MAX_ZONE_NAME)
        name = name[0 .. MAX_ZONE_NAME];
    foreach (i; 0 .. prof.zoneCount)
        if (prof.zones[i].kind == kind && prof.zones[i].name == name)
            return cast(ushort) i;
    if (prof.zoneCount >= MAX_PROFILE_ZONES) {
        ++prof.overflow;
        return NO_ZONE;
    }
    immutable id = cast(ushort) prof.zoneCount++;
    ZoneInfo z;
    z.nameBuf[0 .. name.length] = name[];
    z.nameLen = cast(ubyte) name.length;
    z.kind = kind;
    z.parent = parent;
    z.depth = depth;
    prof.zones[id] = z;
    prof.acc[id] = ZoneAccum.init;
    return id;
}

/// The innermost open CPU zone, or NO_ZONE.
ushort currentZone() nothrow @nogc {
    return prof.stackDepth ? prof.stackZone[prof.stackDepth - 1] : NO_ZONE;
}

/// Add `ms` to zone `id` for the current frame (GPU timings and samples use this).
void addZoneTime(ushort id, double ms) nothrow @nogc {
    if (id >= prof.zoneCount)
        return;
    prof.acc[id].frameMs += ms;
    ++prof.acc[id].frameCalls;
}

/// Record a finished event for the trace (no-op unless tracing).
/// `thread` is 0 for the frame thread (see `ProfileEvent.thread`).
void traceEvent(ushort id, ubyte depth, ZoneKind kind, long startNs, long endNs, ubyte thread = 0) nothrow @nogc {
    if (prof.ringOn) {
        auto n = &prof.ringCount[prof.ringSlot];
        if (*n < prof.ringPerFrame)
            prof.ring[prof.ringSlot * prof.ringPerFrame + (*n)++] = ProfileEvent(id, depth, kind, thread, startNs, endNs);
        else
            ++prof.ringOverflow;
    }
    if (!prof.tracing || prof.traceLen >= prof.trace.length)
        return;
    prof.trace[prof.traceLen++] = ProfileEvent(id, depth, kind, thread, startNs, endNs);
}

private bool beginZone(ushort id) nothrow @nogc {
    if (prof.stackDepth >= MAX_ZONE_DEPTH) {
        ++prof.overflow;
        return false;
    }
    prof.stackZone[prof.stackDepth] = id;
    prof.stackStart[prof.stackDepth] = profilerNowNs();
    ++prof.stackDepth;
    return true;
}

private void endZone() nothrow @nogc {
    if (prof.stackDepth == 0)
        return;
    --prof.stackDepth;
    immutable id = prof.stackZone[prof.stackDepth];
    immutable start = prof.stackStart[prof.stackDepth];
    immutable end = profilerNowNs();
    if (prof.sink !is null) {
        workerPush(id, cast(ubyte) prof.stackDepth, start, end);
        return;
    }
    addZoneTime(id, (end - start) / 1e6);
    traceEvent(id, cast(ubyte) prof.stackDepth, ZoneKind.cpu, start, end);
}

// ----------------------------------------------------------------------------- frames

/// Close the CPU frame: drains the worker threads, then commits every CPU and sample zone
/// (App.endFrame calls it). The root zone "frame" holds the time between consecutive calls.
void profilerEndFrame() nothrow @nogc {
    if (!prof.enabled)
        return;
    drainThreads();
    immutable now = profilerNowNs();
    if (prof.frameZone == NO_ZONE)
        prof.frameZone = registerZone("frame", ZoneKind.cpu, NO_ZONE, 0);
    if (prof.lastFrameNs >= 0 && prof.frameZone != NO_ZONE) {
        addZoneTime(prof.frameZone, (now - prof.lastFrameNs) / 1e6);
        traceEvent(prof.frameZone, 0, ZoneKind.cpu, prof.lastFrameNs, now);
    }
    prof.lastFrameNs = now;
    foreach (i; 0 .. prof.zoneCount)
        if (prof.zones[i].kind != ZoneKind.gpu)
            commit(cast(ushort) i);
    ++prof.frameIndex;
    if (prof.ringOn)
        ringAdvance(now);
}

/// Close a GPU frame (GpuProfiler calls it after reading one frame of timestamps).
void profilerEndGpuFrame() nothrow @nogc {
    if (!prof.enabled)
        return;
    foreach (i; 0 .. prof.zoneCount)
        if (prof.zones[i].kind == ZoneKind.gpu)
            commit(cast(ushort) i);
}

private void commit(ushort id) nothrow @nogc {
    auto a = &prof.acc[id];
    immutable ms = cast(float) a.frameMs;
    a.totalMs += a.frameMs;
    a.totalCalls += a.frameCalls;
    ++a.frames;
    if (ms > a.maxMs)
        a.maxMs = ms;
    if (prof.history.length) {
        prof.history[id * PROFILE_HISTORY + a.histCursor] = ms;
        a.histCursor = (a.histCursor + 1) % PROFILE_HISTORY;
        if (a.histFilled < PROFILE_HISTORY)
            ++a.histFilled;
    }
    a.frameMs = 0;
    a.frameCalls = 0;
}

// ----------------------------------------------------------------------------- reports

/// Statistics of every zone, depth-first (children after their parent, in registration order).
/// Allocates: call it outside the frame loop.
ZoneReport[] profilerReport() {
    import std.algorithm : sort;
    ZoneReport[] rows;
    void visit(ushort parent) {
        foreach (i; 0 .. prof.zoneCount) {
            if (prof.zones[i].parent != parent || i == parent)
                continue;
            const z = &prof.zones[i];
            const a = &prof.acc[i];
            ZoneReport r;
            r.nameBuf = z.nameBuf;
            r.nameLen = z.nameLen;
            r.kind = z.kind;
            r.id = cast(ushort) i;
            r.parent = z.parent;
            r.depth = z.depth;
            r.frames = a.frames;
            if (a.frames) {
                r.meanMs = a.totalMs / a.frames;
                r.callsPerFrame = cast(double) a.totalCalls / a.frames;
            }
            r.maxMs = a.maxMs;
            if (a.histFilled && prof.history.length) {
                float[] h = prof.history[i * PROFILE_HISTORY .. i * PROFILE_HISTORY + a.histFilled].dup;
                sort(h);
                float at(float p) { return h[cast(size_t)((h.length - 1) * p / 100.0f)]; }
                r.p50 = at(50);
                r.p95 = at(95);
                r.p99 = at(99);
            }
            rows ~= r;
            visit(cast(ushort) i);
        }
    }
    visit(NO_ZONE);
    return rows;
}

/// Walk the zone tree depth-first without allocating (overlays): `dg(name, kind, depth,
/// recentMs)` where `recentMs` is the mean of the last `window` frames. Stops when `dg`
/// returns false.
void profilerVisit(scope bool delegate(scope const(char)[] name, ZoneKind kind, ubyte depth,
        double recentMs) nothrow @nogc @safe dg, uint window = 60) nothrow @nogc {
    bool walk(ushort parent) nothrow @nogc @safe {
        foreach (i; 0 .. prof.zoneCount) {
            if (prof.zones[i].parent != parent || i == parent)
                continue;
            const a = &prof.acc[i];
            double sum = 0;
            immutable n = a.histFilled < window ? a.histFilled : window;
            foreach (k; 0 .. n) {
                immutable idx = (a.histCursor + PROFILE_HISTORY - 1 - k) % PROFILE_HISTORY;
                sum += prof.history[i * PROFILE_HISTORY + idx];
            }
            if (!dg(prof.zones[i].name, prof.zones[i].kind, prof.zones[i].depth, n ? sum / n : 0))
                return false;
            if (!walk(cast(ushort) i))
                return false;
        }
        return true;
    }
    if (prof.history.length)
        walk(NO_ZONE);
}

/// Start recording individual events (up to `maxEvents`, then recording stops by itself).
void startProfilerTrace(size_t maxEvents = 1 << 18) {
    if (prof.trace.length < maxEvents)
        prof.trace = new ProfileEvent[maxEvents];
    prof.traceLen = 0;
    prof.tracing = true;
}

void stopProfilerTrace() nothrow @nogc { prof.tracing = false; }

/// Start the flight recorder: keep the events of the last `frames` closed frames (at most
/// `maxEventsPerFrame` each; extra events are counted in `profilerRingOverflow`). Allocates once
/// (`(frames + 1) * maxEventsPerFrame` events); recording is then allocation-free. Independent
/// of `startProfilerTrace`. Restarting clears the ring.
void startProfilerRing(uint frames = 30, uint maxEventsPerFrame = 4096) {
    assert(frames > 0 && maxEventsPerFrame > 0);
    immutable slots = frames + 1;
    if (prof.ringFrames != frames || prof.ringPerFrame != maxEventsPerFrame) {
        prof.ring = new ProfileEvent[slots * maxEventsPerFrame];
        prof.ringCount = new uint[slots];
        prof.ringFrameIdx = new ulong[slots];
        prof.ringFrameStart = new long[slots];
        prof.ringFrames = frames;
        prof.ringPerFrame = maxEventsPerFrame;
    }
    prof.ringCount[] = 0;
    prof.ringSlot = 0;
    prof.ringFilled = 0;
    prof.ringOverflow = 0;
    prof.ringFrameIdx[0] = prof.frameIndex;
    prof.ringFrameStart[0] = prof.lastFrameNs >= 0 ? prof.lastFrameNs : profilerNowNs();
    prof.ringOn = true;
}

/// Stop recording into the ring (its content stays available to `profilerRingJson`).
void stopProfilerRing() nothrow @nogc { prof.ringOn = false; }

bool profilerRingActive() nothrow @nogc { return prof.ringOn; }

/// Closed frames currently held by the ring (up to the `frames` given to `startProfilerRing`).
uint profilerRingFrameCount() nothrow @nogc { return prof.ringFilled; }

/// Events dropped because a frame went over `maxEventsPerFrame`.
uint profilerRingOverflow() nothrow @nogc { return prof.ringOverflow; }

private void ringAdvance(long now) nothrow @nogc {
    immutable slots = prof.ringFrames + 1;
    prof.ringSlot = (prof.ringSlot + 1) % slots;
    prof.ringCount[prof.ringSlot] = 0;
    prof.ringFrameIdx[prof.ringSlot] = prof.frameIndex;
    prof.ringFrameStart[prof.ringSlot] = now;
    if (prof.ringFilled < prof.ringFrames)
        ++prof.ringFilled;
}

/// Visit the ring's closed frames, oldest first: `dg(frameIndex, frameStartNs, events)`.
/// Allocation-free; the events slice is only valid during the call.
void profilerRingVisit(scope void delegate(ulong frame, long startNs, scope const(ProfileEvent)[] events)
        nothrow @nogc @safe dg) nothrow @nogc {
    if (prof.ringFrames == 0)
        return;
    immutable slots = prof.ringFrames + 1;
    foreach (k; 0 .. prof.ringFilled) {
        immutable s = (prof.ringSlot + slots - prof.ringFilled + k) % slots;
        dg(prof.ringFrameIdx[s], prof.ringFrameStart[s],
            prof.ring[s * prof.ringPerFrame .. s * prof.ringPerFrame + prof.ringCount[s]]);
    }
}

/// The ring's closed frames as Chrome Trace Event JSON, oldest first, with an instant event
/// `"frame N"` (`args.index` = N) at the start of each frame. Call it when the game detects a slow
/// frame (after `profilerEndFrame`, so that frame is in the ring). Allocates.
string profilerRingJson() {
    import std.array : appender;
    import std.format : formattedWrite; // lint:allow(no-format-in-hotpath): on-demand Chrome Trace JSON export
    ProfileEvent[] events;
    size_t[] slotsInOrder;
    if (prof.ringFrames) {
        immutable slots = prof.ringFrames + 1;
        foreach (k; 0 .. prof.ringFilled) {
            immutable sl = (prof.ringSlot + slots - prof.ringFilled + k) % slots;
            slotsInOrder ~= sl;
            events ~= prof.ring[sl * prof.ringPerFrame .. sl * prof.ringPerFrame + prof.ringCount[sl]];
        }
    }
    auto o = appender!string();
    writeTraceJson(o, events, (ref typeof(o) w) {
        foreach (sl; slotsInOrder)
            w.formattedWrite(`,{"name":"frame %d","ph":"i","s":"g","pid":1,"tid":1,"ts":%.3f,"args":{"index":%d}}`,
                prof.ringFrameIdx[sl], prof.ringFrameStart[sl] / 1000.0, prof.ringFrameIdx[sl]);
    });
    return o[];
}

/// Recorded events so far.
const(ProfileEvent)[] profilerTraceEvents() nothrow @nogc { return prof.trace[0 .. prof.traceLen]; }

/// The recorded events as Chrome Trace Event JSON ("X" events; CPU on tid 1, GPU on tid 2,
/// worker thread slot `n` on tid `3 + n`, named after `registerProfilerThread`).
string profilerTraceJson() {
    import std.array : appender;
    auto o = appender!string();
    writeTraceJson(o, prof.trace[0 .. prof.traceLen]);
    return o[];
}

/// Chrome Trace Event JSON of `events`; `extra` is called before the closing bracket to add
/// events of its own (each starting with a comma).
private void writeTraceJson(O)(ref O o, scope const(ProfileEvent)[] events,
        scope void delegate(ref O) @safe extra = null) {
    import std.format : formattedWrite; // lint:allow(no-format-in-hotpath): on-demand Chrome Trace JSON export
    o.put(`{"displayTimeUnit":"ms","traceEvents":[`);
    o.put(`{"name":"thread_name","ph":"M","pid":1,"tid":1,"args":{"name":"CPU"}},`);
    o.put(`{"name":"thread_name","ph":"M","pid":1,"tid":2,"args":{"name":"GPU"}}`);
    bool[MAX_PROFILER_THREADS] named;
    foreach (ref e; events) {
        if (e.thread == 0 || e.thread > MAX_PROFILER_THREADS || named[e.thread - 1])
            continue;
        named[e.thread - 1] = true;
        o.formattedWrite(`,{"name":"thread_name","ph":"M","pid":1,"tid":%d,"args":{"name":"%s"}}`,
            2 + e.thread, prof.threadNames[e.thread - 1][0 .. prof.threadNameLen[e.thread - 1]]);
    }
    foreach (ref e; events) {
        const z = &prof.zones[e.zone];
        immutable tid = e.thread ? 2 + e.thread : e.kind == ZoneKind.gpu ? 2 : 1;
        o.formattedWrite(`,{"name":"%s","cat":"%s","ph":"X","pid":1,"tid":%d,"ts":%.3f,"dur":%.3f}`,
            e.thread ? z.shortName() : z.name(), e.kind == ZoneKind.gpu ? "gpu" : "cpu", tid,
            e.startNs / 1000.0, (e.endNs - e.startNs) / 1000.0);
    }
    if (extra !is null)
        extra(o);
    o.put("]}");
}

/// Forget every zone and statistic (tests; ids held by call sites become stale).
void resetProfilerForTests() {
    immutable on = prof.enabled;
    prof = ProfilerState.init;
    enableProfiler(on);
}

unittest {
    resetProfilerForTests();
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    static void work() nothrow @nogc {
        auto outer = profileZone!"test.outer"();
        {
            auto inner = profileZone!"test.inner"();
            profileSample!"test.inner.sample"(1.5);
        }
        auto inner2 = profileZone!"test.inner"(); // second call in the same frame
    }
    foreach (_; 0 .. 10) {
        work();
        profilerEndFrame();
    }
    auto rows = profilerReport();
    size_t outer = size_t.max, inner = size_t.max, sample = size_t.max;
    foreach (i, ref r; rows) {
        if (r.name == "test.outer") outer = i;
        if (r.name == "test.inner") inner = i;
        if (r.name == "test.inner.sample") sample = i;
    }
    assert(outer != size_t.max && inner == outer + 1 && sample == inner + 1);
    assert(rows[inner].parent == rows[outer].id && rows[inner].depth == 1);
    assert(rows[sample].parent == rows[inner].id && rows[sample].kind == ZoneKind.sample);
    assert(rows[inner].callsPerFrame == 2.0);
    assert(rows[sample].meanMs == 1.5 && rows[sample].p50 == 1.5f && rows[sample].maxMs == 1.5f);
    assert(rows[outer].frames == 10);
}

unittest {
    // Disabled profiler: zones are no-ops; GPU zones commit only on GPU frames; trace JSON.
    resetProfilerForTests();
    {
        auto z = profileZone!"test.off"();
    }
    assert(profilerReport().length == 0);
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    startProfilerTrace(16);
    immutable g = registerZone("gpu.test", ZoneKind.gpu, NO_ZONE, 0);
    addZoneTime(g, 2.0);
    {
        auto z = profileZone!"test.traced"();
    }
    profilerEndFrame();
    traceEvent(g, 0, ZoneKind.gpu, 0, 2_000_000);
    profilerEndGpuFrame();
    stopProfilerTrace();
    import std.algorithm : canFind;
    immutable json = profilerTraceJson();
    assert(json.canFind(`"name":"test.traced"`) && json.canFind(`"tid":2`));
    foreach (r; profilerReport())
        if (r.name == "gpu.test")
            assert(r.frames == 1 && r.meanMs == 2.0);
}

unittest {
    // profilerVisit: depth-first, recent mean, early stop; no allocation on the walk.
    resetProfilerForTests();
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    foreach (_; 0 .. 3) {
        {
            auto a = profileZone!"visit.a"();
            profileSample!"visit.a.s"(2.0);
        }
        profilerEndFrame();
    }
    string order;
    double sMs = -1;
    profilerVisit((scope const(char)[] name, ZoneKind kind, ubyte depth, double ms) nothrow @nogc @safe {
        if (name == "visit.a.s") sMs = ms;
        return true;
    });
    assert(sMs == 2.0);
    int seen;
    profilerVisit((scope const(char)[] name, ZoneKind kind, ubyte depth, double ms) nothrow @nogc @safe {
        ++seen;
        return false;
    });
    assert(seen == 1);
}

unittest {
    // Flight recorder: after 1000 frames with N = 30 the ring holds exactly frames 970..999.
    resetProfilerForTests();
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    startProfilerRing(30, 16);
    scope (exit) stopProfilerRing();
    foreach (_; 0 .. 1000) {
        {
            auto z = profileZone!"ring.work"();
        }
        profilerEndFrame();
    }
    assert(profilerRingFrameCount() == 30 && profilerRingOverflow() == 0);
    ulong first = ulong.max, last, frames;
    profilerRingVisit((ulong f, long startNs, scope const(ProfileEvent)[] evs) nothrow @nogc @safe {
        if (first == ulong.max) first = f;
        last = f;
        ++frames;
        assert(evs.length == 2); // ring.work + the root "frame"
    });
    assert(first == 970 && last == 999 && frames == 30);
    import std.algorithm : canFind, count;
    immutable json = profilerRingJson();
    assert(json.count(`"name":"ring.work"`) == 30 && json.count(`"name":"frame",`) == 30);
    assert(json.canFind(`"index":970}`) && json.canFind(`"index":999}`) && !json.canFind(`"index":969}`));
}

unittest {
    // Flight recorder: fewer frames than N, and the per-frame cap.
    resetProfilerForTests();
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    profilerEndFrame(); // the root "frame" event needs a previous frame
    startProfilerRing(8, 3);
    scope (exit) stopProfilerRing();
    foreach (_; 0 .. 5) {
        foreach (k; 0 .. 4) {
            auto z = profileZone!"ring.many"();
        }
        profilerEndFrame();
    }
    assert(profilerRingFrameCount() == 5);
    assert(profilerRingOverflow() == 5 * 2); // 5 events per frame (4 zones + frame), 3 kept
}
