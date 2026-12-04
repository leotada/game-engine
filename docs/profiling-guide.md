# Profiling guide: finding what makes a frame slow

A practical walkthrough of the engine's profiler for game developers: how to turn it on, how to
instrument your code, and step-by-step recipes for the usual questions ("why is every frame slow?",
"what was that hitch?", "is it the CPU or the GPU?"). The full API reference, limits and internals
are in [profiling.md](profiling.md).

## 1. Turn it on

The profiler is off by default and costs one branch per zone while off, so it is safe to leave the
zones in shipping code. Turn it on once, outside the frame loop, typically behind a debug flag:

```d
import engine.devtools.profiler;

if (args.canFind("--profile")) {
    enableProfiler(true);    // allocates ~1.2 MB of history once
    startProfilerRing(30);   // optional: keep the last 30 frames for hitch dumps (section 5)
}
```

`App.endFrame` closes each profiler frame for you (`profilerEndFrame`). If you drive your own loop,
call `profilerEndFrame()` once per frame, after the submit.

Out of the box you already get: the renderer (`renderer.*`), every scene pass (`scene.*`), shadows,
post, terrain, decals, water, UI, Box3D's step profile (`box3d.*`), GPU timings per pass (`gpu.*`) and
the per-frame wgpu call counts (`gpu.count.*`). The full list is in
[profiling.md](profiling.md#what-the-engine-instruments).

## 2. Instrument your game

```d
void aiSystem(ref World w, float dt) {
    auto z = profileZone!"game.ai"();             // CPU time until the end of the scope
    {
        auto p = profileZone!"game.ai.pathfind"();  // nested: a child row in the report
        ...
    }
}

profileSample!"game.netRecv"(ms);                  // a duration you measured yourself
profileCount!"game.npcsActive"(activeNpcs);        // a per-frame count, not a time
```

- Names are compile-time strings: no allocation, ever. Use dotted names (`game.ai.pathfind`); keep
  them under 62 characters.
- `profileZone`, `profileSample` and `profileCount` are `@nogc nothrow`, so they fit in `@nogc`
  systems.
- A zone's place in the tree is decided the first time its name is seen (its parent is the zone open
  then). Give a zone that is called from several places a name per call site if you want them apart.
- Several sequential phases in one scope: close each zone explicitly (`a.close();`) before opening
  the next.
- Zones inside `JobQueue` jobs work as-is (section 6). For a thread of your own, call
  `registerProfilerThread("name")` at its start and `unregisterProfilerThread()` before it exits.

## 3. Look at the numbers

Three ways, from live to offline:

| Tool | When | How |
|---|---|---|
| Overlay | while playing | `overlay.addProfiler(0.05)` in your `DebugOverlay` frame: the zone tree, mean of the last 60 frames, rows under 0.05 ms hidden |
| Report | at exit or on a key | `profilerReport()` → rows with mean, p50/p95/p99, max and calls per frame (allocates: not per frame) |
| Trace | for one bad moment | `profilerRingJson()` (last N frames) or `startProfilerTrace()` + `profilerTraceJson()` → open the file in <https://ui.perfetto.dev> |

A report printer to copy:

```d
import std.stdio : writefln;
foreach (r; profilerReport()) {
    if (r.kind == ZoneKind.counter)
        writefln("%-40s mean %8.1f max %8.0f /frame", r.name, r.meanMs, r.maxMs);
    else
        writefln("%*s%-*s %s mean %.3f p95 %.3f max %.3f ms x%.1f", r.depth * 2, "", 40 - r.depth * 2,
            r.name, r.kind, r.meanMs, r.p95, r.maxMs, r.callsPerFrame);
}
```

Reading a row: **mean** is the average cost per frame (frames where the zone did not run count as 0),
**p95/p99** show how bad the bad frames are, **max** is the single worst frame since the last
`resetProfilerStats()`. Call `resetProfilerStats()` after loading so the warm-up does not pollute the
numbers.

## 4. Recipe: every frame is slow

1. Load the scene, play for a few seconds, call `resetProfilerStats()`, play 10-20 s more, print the
   report.
2. Compare the root `frame` (CPU frame time) with `gpu.frame` (measured GPU work).
   - `frame` much larger than `gpu.frame` → **CPU bound**. Go down the CPU tree: the biggest mean
     under `frame` is the culprit; open its children until a leaf remains.
   - `gpu.frame` close to `frame` → **GPU bound**. Look at the largest `gpu.*` pass (`gpu.shadows`,
     `gpu.scene.opaque`, `gpu.post`, ...), then reduce that pass's work (shadow distance and cascades,
     draw count, resolution of the effect).
3. Waiting shows up as time in `renderer.acquire`, `renderer.submit.queue` or `renderer.present`: the
   CPU is waiting for the GPU (or for vsync), it is not doing work there.
4. `renderer.submit.finish` is wgpu validating the frame's commands on the CPU. It grows with the
   amount of commands, so read it next to the counters: `gpu.count.draws`, `gpu.count.setBindGroup`,
   `gpu.count.setPipeline`, `gpu.count.setBuffer`, `gpu.count.renderPasses`. Fewer, larger batches
   (instancing, static buffers, shared materials) lower both.

## 5. Recipe: a hitch (one slow frame)

Averages hide hitches. Use the flight recorder: it always keeps the last N frames, and you dump it
when you see a slow one.

```d
startProfilerRing(30);                 // once (allocates the ring once)

// every frame, after App.endFrame:
immutable ms = frameMs;                // your measured frame time
if (ms > 2 * budgetMs && cooldown == 0) {
    std.file.write(format("hitch_%s.json", profilerFrameIndex()), profilerRingJson());
    cooldown = 120;                    // do not dump every frame of a long stall
}
```

Open the file in Perfetto. Each frame starts with a `frame N` marker; the slow frame is the last one.
What to look for in that frame:

| You see | It means | Do |
|---|---|---|
| a `*.create.*` zone (`scene.create.pipeline`, `post.create.bindGroup`, ...) | a GPU object was built on first use | warm it up during loading (draw the material once behind the loading screen) |
| `gpu.count.pipelinesCreated` / `bindGroupsCreated` / `texturesCreated` above 0 in that frame | same, counted | same |
| `gpu.count.bufferWriteKB` / `textureWriteKB` spike | a large upload | stream it over several frames or move it to loading |
| a long `gc.frameSlack` or a gap with no zone | a GC collection or untracked code | see [incremental-gc-research.md](incremental-gc-research.md); add zones around the suspect code |
| `renderer.submit.finish` far above its usual value | wgpu-core validation work: more commands than usual, or a first use | compare the `gpu.count.*` rows of that frame with a normal frame |
| the CPU frame was normal but the next frames are slow on the GPU | the GPU lowered its clock while waiting | [GPU clocks and CPU spikes](profiling.md#gpu-clocks-and-cpu-spikes) |

GPU timings arrive 2-3 frames after their frame. To see the GPU side of a hitch, dump a few frames
after detecting it (keep a countdown), or use a ring a bit larger than you need.

Without a ring, `startProfilerTrace(maxEvents)` records linearly from now until the buffer is full:
good for a scripted capture ("record frames 300 to 400").

## 6. Recipe: work on worker threads

```d
JobQueue jobs;
jobs.start(2, 64, "deform");            // workers show up as "deform.0", "deform.1"

static void dent(ref DentJob j) @safe nothrow {
    auto z = profileZone!"vehicle.dent"();
    ...
}
```

- In the report, a worker zone is the sample row `deform.0.vehicle.dent`, with its time per frame. The
  time is counted in the frame that drains it (the next `profilerEndFrame`), not in the frame that
  submitted the job.
- In the trace, each worker is its own track, so you can see whether a job overlapped the frame or the
  frame waited for it (`jobs.finish` blocking shows up as time in your own zone around `finish`).
- `profileSample` and `profileCount` do nothing on worker threads: push them from the frame thread.
- Box3D's internal worker threads are not tracked; its `box3d.*` samples cover the solver.

## 7. Recipe: compare two builds or settings

1. Run the same scripted scene (fixed camera path or a headless benchmark such as
   `dub run --config=openworld-bench -- --headless-frames=600 --gpu-profile`).
2. `resetProfilerStats()` after the warm-up, print the report at the end, diff the two outputs.
3. Compare means for steady costs and p95/p99 for stutter. Pin the GPU clocks when measuring GPU
   times (see [profiling.md](profiling.md#gpu-clocks-and-cpu-spikes)).
4. Measure release builds (`--build=release`, LDC) for absolute numbers; debug DMD builds are several
   times slower on CPU and are only good for relative comparisons.

## 8. Cheat sheet

| Call | What it does |
|---|---|
| `enableProfiler(bool)` | turn on/off (frame thread) |
| `profileZone!"name"()` | scoped CPU zone |
| `profileSample!"name"(ms)` | add a measured duration under the open zone |
| `profileCount!"name"(n)` | per-frame count (root `ZoneKind.counter` row) |
| `registerProfilerThread(name)` / `unregisterProfilerThread()` | send a thread's zones to the frame thread |
| `profilerReport()` / `profilerVisit(dg)` | statistics (allocating / allocation-free) |
| `resetProfilerStats()` | clear statistics (after warm-up) |
| `startProfilerRing(n)` / `profilerRingJson()` | flight recorder of the last n frames |
| `startProfilerTrace()` / `profilerTraceJson()` | linear trace capture |
| `gpuFrameStats()` | wgpu call counts of the last frame (`engine.gpu.frame_stats`) |
| `DebugOverlay.addProfiler(minMs)` | live tree in the overlay |
| `./df live profile [frames=60]` | query top CPU/GPU zones and `wgpuCallStats` from a running `--ipc` dev build |
| `profilerOverflow()`, `profilerThreadDropped()`, `profilerRingOverflow()` | events lost to full tables or rings |
