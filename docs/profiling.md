# Profiling: CPU zones, GPU pass timings and traces

The engine ships a native frame profiler (`engine.devtools.profiler`) and a GPU timestamp profiler
(`engine.gpu.gpu_profiler`). Together they break a frame down into hierarchical CPU zones, per-pass GPU
times and Box3D's own step profile, with percentiles and an optional Chrome/Perfetto trace.

This page is the reference. For step-by-step recipes (slow frames, hitches, worker threads,
comparisons) start with the [profiling guide](profiling-guide.md).

## Quick start

```d
import engine.devtools.profiler;

enableProfiler(true);            // once, outside the frame loop (allocates ~1.2 MB of history)
startProfilerTrace();            // optional: record individual events for a trace file

while (app.running()) {
    // ... App.beginFrame / your systems / App.endFrame
    // App.endFrame calls profilerEndFrame() for you.
}

foreach (r; profilerReport())    // tree order, allocates: not per frame
    writefln("%*s%-40s %s mean %.3f p95 %.3f max %.3f calls %.1f", r.depth * 2, "", r.name, r.kind,
        r.meanMs, r.p95, r.maxMs, r.callsPerFrame);
std.file.write("trace.json", profilerTraceJson()); // open in https://ui.perfetto.dev
```

The profiler is **off by default**. While off, a zone costs one branch and the GPU profiler records
nothing. Everything on the frame path is `@nogc nothrow`.

## Concepts

| Kind | Source | When it is committed |
|---|---|---|
| `ZoneKind.cpu` | `profileZone!"name"()` scoped wall-clock timers | `profilerEndFrame()` (called by `App.endFrame`) |
| `ZoneKind.gpu` | timestamp pairs (`gpuScope`, `gpuFrameScope`, ...) | when the GPU frame's readback is mapped, 2-3 frames later |
| `ZoneKind.sample` | `profileSample!"name"(ms)` values pushed by code | `profilerEndFrame()` |
| `ZoneKind.counter` | `profileCount!"name"(n)` per-frame counts (root rows; the "ms" fields hold counts) | `profilerEndFrame()` |

- **Names are compile-time strings.** Each call site resolves its zone id once (a thread-local static
  per template instance) and never allocates. Use dotted names (`scene.end.opaque`) for readability.
- **The tree** comes from nesting: a zone's parent is the zone open when its name is first seen. GPU
  scopes nest the same way under the root `gpu.frame`; samples are children of the open CPU zone.
- **Statistics per zone:** mean per frame (frames where the zone did not run count as 0), p50/p95/p99
  over the last `PROFILE_HISTORY` (600) frames, max, and calls per frame. `resetProfilerStats()`
  clears them (for example after a warm-up) without invalidating zone ids.
- **Frame thread and workers:** the statistics live on the frame thread (the one that calls
  `enableProfiler` and `profilerEndFrame`). Worker threads that call `registerProfilerThread` (every
  `JobQueue` worker does) send their zones to it; see [Worker threads](#worker-threads).

## CPU zones

```d
void update() {
    auto z = profileZone!"mygame.ai"();       // closes at the end of the scope
    ...
}

auto a = profileZone!"mygame.phaseA"();
...
a.close();                                     // sequential phases in one scope (LIFO order)
auto b = profileZone!"mygame.phaseB"();
```

`profileSample!"mygame.pathfind"(ms)` adds a value you measured yourself (several calls per frame add up).

## Worker threads

```d
// JobQueue workers register themselves as "<name>.<n>" ("jobs.0", "jobs.1", ...):
jobs.start(2, 64, "deform");
static void dent(ref Dent d) @safe nothrow {
    auto z = profileZone!"vehicle.dent"();   // recorded on the worker
    ...
}

// Your own thread:
void audioThread() {
    registerProfilerThread("audio");
    scope (exit) unregisterProfilerThread();
    ... { auto z = profileZone!"audio.mix"(); ... }
}
```

- A registered worker writes its zones into a lock-free ring of its own (`THREAD_EVENT_CAPACITY` =
  8192 events, allocated with `malloc` on its first event). It never touches the frame thread's tables.
- `profilerEndFrame` drains every ring. Each worker zone becomes a `ZoneKind.sample` row named
  `"<thread>.<zone>"` (`deform.0.vehicle.dent`), nested like on the worker, so `profilerReport`,
  `profilerVisit` and the overlay show the per-frame time spent in it. Time is counted in the frame
  that drains it, not the frame that submitted the job.
- In the trace, each worker has its own track: tid `3 + slot`, named after the thread.
- Up to `MAX_PROFILER_THREADS` (32) registered threads and `MAX_THREAD_ZONES` (128) zone names per
  thread. Events lost to a full ring are counted in `profilerThreadDropped()`.
- Register once per thread, at its start, and unregister before it exits. `profileSample` does nothing
  on a worker. Box3D's own worker threads are not covered (its `box3d.*` samples are pushed from the frame
  thread).
- With the profiler off a worker zone costs two branches (the thread-local "registered" flag, then the
  global "enabled" flag).

## GPU scopes

Available when the device was created with the timestamp features. `GpuContext` requests
`TimestampQuery`, `TimestampQueryInsideEncoders` and `TimestampQueryInsidePasses` when the adapter
has all three; `GpuContext.timestampsSupported()` and `gpuProfilerSupported()` report the result.
Set `ENGINE_NO_GPU_TIMESTAMPS=1` to opt out (tests the fallback: GPU calls become no-ops).

| API | Writes the timestamps on | Use it for |
|---|---|---|
| `gpuScope!"gpu.x"(encoder)` | the command encoder | work between passes (no pass may be open) |
| `gpuPassScope!"gpu.x"(pass)` / `gpuPassBegin` + `gpuPassEnd` | one render pass | segments of one pass; begin and end on the same pass object |
| `gpuComputeScope!"gpu.x"(pass)` / `gpuComputeBegin` + `gpuComputeEnd` | one compute pass | dispatches |
| `gpuFrameScope!"gpu.x"(frame)` | whatever is open on the `FrameContext` at each end (pass, else encoder) | scene code that may `suspendScenePass` / `resumeScenePass` in the middle (water snapshots the opaque scene) |

Frame cycle (handled by `Renderer`):

1. `Renderer.beginFrame` → `gpuProfilerCollect()`: polls the device without blocking and commits every
   frame whose readback buffer is mapped.
2. Scopes write timestamps into one query set (up to `MAX_GPU_SCOPES` = 256 per frame; extra scopes are
   ignored).
3. `Renderer.endFrame` → `gpuProfilerResolve(encoder)` before finishing the encoder: resolve the queries
   and copy them into one of `GPU_READBACK_SLOTS` (4) mappable buffers. If all are still in flight the
   frame is skipped (`gpuProfilerDroppedFrames()`).
4. After submit → `gpuProfilerAfterSubmit()` maps that buffer asynchronously.

Scopes recorded on other encoders in the same frame (the water simulation, the IBL bake) use the same
query set and are resolved by the frame's main encoder.

`gpu.frame` is the **sum of the top-level scopes**: the measured GPU work of the frame. It excludes idle
gaps between submissions, so compare it to the CPU frame time to see which side limits the frame. Work
that no scope covers (pass load/store, clears) is not in it.

## What the engine instruments

| Area | CPU zones | GPU scopes |
|---|---|---|
| App / Renderer | `app.beginFrame` (`renderer.gpuReadback`), `app.resolvePost` (`renderer.acquire`, `renderer.post`, `post.autoExposure`, `post.fxaaQuality`, `post.smaa`, `post.cmaa2`, `post.sharpen`), `app.endFrame` (`renderer.submit`, `renderer.present`, `gc.frameSlack`), `renderer.snapshotOpaque`, root `frame` | `gpu.post` (`autoExposure`, `bloom`, `tonemap`, `fxaa`, `fxaaQuality`, `smaa` (`edges`, `weights`, `blend`), `cmaa2` (`edges`, `shapes`, `apply`, `copy`), `sharpen`, custom passes), `gpu.ui`, `gpu.snapshotOpaque`, `gpu.post.afterUi` |
| `Scene3DTextured` | `scene.begin`; `scene.shadows` (`lights`, `prepare`, `upload`, `casters`, `encode`); `scene.end` (`uniforms`, `clusterCull`, `skinUpload`, `prepare`, and per pass `opaque` / `ssr` / `alpha` / `additive` with `sort`, `batches`, `static`, `hooks`, `postHooks`, `sky`, `transparentHooks`) | `gpu.shadows` (`cascades`, `directional`, `points`, `spots`), `gpu.clusterCull`, `gpu.scene.<pass>` and the same segments |
| Static GPU culling | `scene.staticCull` | `gpu.staticCull` |
| Ambient occlusion | `scene.gtao` | `gpu.gtao` (`depth`, `ao`, `blur`, `composite`) |
| Volumetric light | `scene.volumetric` | `gpu.volumetric` (`march`, `blur`, `composite`) |
| Terrain / decals / water | `terrain.update`, `terrain.draw`, `decals.update` (culling and upload; decals are shaded inside the lit passes), `water.update`, `water.draw` | `gpu.terrain`, `gpu.water`, `gpu.water.sim` |
| IBL | `ibl.bakeStep` | `gpu.ibl.bakeStep` |
| UI | `ui.flush` | (inside `gpu.ui`) |
| Physics | `physics.step` | `box3d.*` samples from `b3World_GetProfile` (`box3d.step` is Box3D's total; `constraints`, `integrate*`, `warmStart`, `solveImpulses`, ... nest inside `solve`) |

### First-use creation zones

GPU objects built lazily inside a frame get a zone of their own, so a first-use spike names its cause
instead of hiding in the enclosing pass (for example `scene.end.additive.batches` taking 12 ms the
first time an additive material is drawn):

| Zone | Where |
|---|---|
| `scene.create.pipeline` | `Scene3DTextured` render-state / vertex-color / skinned pipeline variants (includes compiling a vertex-color shader module) |
| `scene.create.bindGroup` | skin palette bind group (rebuilt when the palette buffer grows) |
| `shadow.create.pipeline` | surface-shader shadow pipelines (displaced, table), alpha-masked caster pipelines |
| `post.create.pipeline`, `post.create.bindGroup`, `post.create.target` | SMAA / CMAA2 pipelines, post bind groups, CMAA2 targets |
| `gtao.create.*`, `volumetric.create.*` | GTAO and volumetric pipelines and bind groups |
| `staticCull.create.bindGroup`, `staticCull.create.view` | GPU static culling tables and per-view buffers (the culling compute pipelines themselves are built without a zone on the first GPU-culled frame; they are reported as `staticCull` on-demand creations) |
| `renderer.create.snapshotTargets`, `renderer.create.opaqueSnapshot` | scene snapshot targets and the opaque snapshot pipeline |
| `sprite.create.bindGroup`, `ui.create.bindGroup` | per-texture bind groups of the sprite and UI batches |
| `water.create.bindGroup`, `water.create.target`, `terrain.create.pipeline` | water surface bind groups and simulation targets, terrain pipeline variants |

A zone's place in the report tree is fixed by where it is first seen, so a creation zone shows under
the pass that first needed it; the trace shows every occurrence where it happened. The per-frame
counts of created objects are in [GPU frame counters](#gpu-frame-counters).

The zone names are fixed, so `scene.create.pipeline` does not say which variant was built. For that,
`Scene3DTextured` logs a warning per pipeline built while it encodes a frame, with the code path, the
CPU time and the variant (shader, render state, layout, vertex colors, or the shadow / culling kind):

```
[WARN ] Pipeline created on demand in scene.end.opaque.static (6.97 ms): color shader=0 layout=48 colored=0 blend=alpha depthWrite=1 doubleSided=0 mask=0 ao=1 depthEqual=0 decals=1 parallax=1 sprite=0 normalXy=0 thin=0
```

It also counts them in the counter row `scene.count.pipelinesOnDemand` and in
`RenderStats.pipelinesOnDemand`, and calls `Scene3DTextured.onPipelineCreated` when set. Build these
pipelines behind a loading screen with `PipelineWarmup`
([graphics/open-world-and-outdoor.md](graphics/open-world-and-outdoor.md#pipeline-warmup-enginescenepipeline_warmup)); after a
complete warmup `gpu.count.pipelinesCreated` and `scene.count.pipelinesOnDemand` stay at 0 during play.

## GPU frame counters

`engine.gpu.frame_stats` counts what each frame asks of wgpu. The counting is done by inlined
wrappers in `bindings.wgpu` around the C calls (one thread-local increment each), so every engine and
game call on the render thread is included without instrumenting call sites.

```d
import engine.gpu.frame_stats;
GpuFrameStats s = gpuFrameStats();   // the frame last submitted by Renderer.endFrame
writefln("draws %s binds %s writes %s KB", s.draws, s.setBindGroup, s.bufferWriteBytes >> 10);
```

| Field | Counts |
|---|---|
| `submits`, `renderPasses`, `computePasses` | queue submits and passes begun |
| `draws` | direct and single indirect draws |
| `multiDraws`, `multiDrawRecords` | multi-draw-indirect calls and the indirect records they issue |
| `dispatches` | compute dispatches |
| `setPipeline`, `setBindGroup`, `setBuffer` | pipeline, bind group and vertex/index buffer binds (render + compute) |
| `bufferWrites` / `bufferWriteBytes`, `textureWrites` / `textureWriteBytes` | `wgpuQueueWriteBuffer` / `wgpuQueueWriteTexture` |
| `pipelinesCreated`, `bindGroupsCreated`, `buffersCreated`, `texturesCreated`, `shaderModulesCreated` | objects created |

- `Renderer.endFrame` snapshots and clears the counters right after its submit
  (`gpuFrameStatsEndFrame`). Calls made between frames (loading) land in the next frame.
  `gpuFrameStatsLive()` reads the frame being recorded.
- With the profiler on, the main counters are also pushed as `ZoneKind.counter` rows
  `gpu.count.renderPasses`, `gpu.count.draws`, `gpu.count.setPipeline`, `gpu.count.setBindGroup`,
  `gpu.count.bufferWrites`, `gpu.count.bufferWriteKB`, `gpu.count.pipelinesCreated`,
  `gpu.count.bindGroupsCreated`, ... so the report gives their mean, p95 and max per frame next to the
  zone times. The overlay hides counter rows (they are not milliseconds).
- `renderer.submit.finish` is wgpu-core validating and tracking every command of the frame: its cost
  grows with `draws + setBindGroup + setPipeline + setBuffer` and with the number of passes. Compare
  it with these counters across frames to tell a heavier frame from a stall.
- Calling a C symbol through its `_`-suffixed declaration (`wgpuQueueWriteBuffer_`) skips the count.

`renderer.submit` is CPU time: wgpu-native validates and records the Vulkan/Metal/DX12 commands at
submit, so a large value there means expensive command recording, not GPU work.

## Reports, overlay and traces

- `profilerReport()` returns `ZoneReport[]` (name, kind, id, parent, depth, mean/p50/p95/p99/max, calls
  per frame) in depth-first order. It allocates; call it outside the frame loop.
- `profilerVisit(dg, window)` walks the tree without allocating and gives the mean of the last `window`
  frames. `DebugOverlay.addProfiler(minMs)` uses it to print the tree in the overlay.
- `./df live profile [frames=60]` queries `profilerReport()` and `gpuFrameStats()` over the local Unix socket from a running `--ipc` dev build (compiled out of release / `player-static` builds).
- `startProfilerTrace(maxEvents)` / `stopProfilerTrace()` / `profilerTraceJson()` produce Chrome Trace
  Event JSON: CPU zones on thread 1, GPU scopes on thread 2, each registered worker on its own thread. GPU events are aligned to their frame's
  submit time, which is an approximation; their durations are exact.
- **Flight recorder:** `startProfilerRing(frames, maxEventsPerFrame)` keeps the events of the last
  `frames` closed frames in a preallocated ring (one allocation at start, nothing per frame).
  `profilerRingJson()` dumps them on demand as Chrome Trace JSON, oldest first, with an instant event
  `"frame N"` at the start of each frame; `profilerRingVisit(dg)` walks them without allocating. It runs
  independently of `startProfilerTrace`. See [Catching a hitch](#catching-a-hitch-with-the-flight-recorder).

### Catching a hitch with the flight recorder

```d
enableProfiler(true);
startProfilerRing(30);                       // last 30 frames, up to 4096 events each

// every frame, after App.endFrame (which calls profilerEndFrame):
if (lastFrameMs > 33 && !dumped) {
    std.file.write("hitch.json", profilerRingJson());  // the slow frame and the 29 before it
    dumped = true;
}
```

Events over `maxEventsPerFrame` in one frame are dropped and counted in `profilerRingOverflow()`.
GPU events arrive 2-3 frames late, so they land in the frame where they were read back; dump a few
frames after the hitch to include its GPU scopes.

## Costs and limits

- Disabled: one branch per zone or scope. Enabled: two `MonoTime` reads per CPU zone (tens of
  nanoseconds) and two timestamp writes per GPU scope. The readback poll (`renderer.gpuReadback`) is
  non-blocking.
- Timestamps written **inside** a render pass are approximate on some drivers (a child scope can read a
  little longer than its parent). Encoder-level timestamps (shadows, compute, post) are exact.
- GPU timings arrive 2-3 frames late; the last frames of a run may be missing from the statistics.
- The zone table holds `MAX_PROFILE_ZONES` (512) names; nesting is limited to `MAX_ZONE_DEPTH` (64).
  Overflows are counted in `profilerOverflow()`.
- Not available on WebAssembly (no native timestamp features); CPU zones still work.
- Zones opened on a thread that did not call `registerProfilerThread` go to that thread's own
  (disabled) profiler and are lost. `JobQueue` workers are registered.

## GPU clocks and CPU spikes

GPUs lower their clock when they go idle, and need several milliseconds to raise it again. When one
frame's CPU work is a few milliseconds late, the GPU waits for the submit, drops its clock, and runs the
**next** frame slowly: every pass gets slower by the same factor, including passes that have nothing to
do with the spike. When the CPU runs ahead again, it then waits in `renderer.submit` (or acquire) for
the GPU to catch up, so a second spike appears a few frames later.

Measured on an RX 6600 (Linux, `amdgpu`, vsync off, ~95% GPU load): a 5 ms CPU spike left the GPU at its
700 MHz floor for ~9 ms of the next frame, which then took 16-20 ms instead of 6.5 ms. The memory clock
did not change. CPU hiccups with no GPU work of their own did the same.

- The fix is on the CPU side: keep frame CPU time even. Spread large work across frames or run it on a
  worker (`engine.core.jobs`). New buffers, `writeBuffer` and barriers are not the cause.
- Uncapped benchmarks (vsync off) are the most sensitive case. For repeatable numbers, pin the clocks
  while measuring. On AMD/Linux: `echo high | sudo tee /sys/class/drm/card*/device/power_dpm_force_performance_level`
  (back to `auto` afterwards), or GameMode with `amd_performance_level=high`.
- To check whether a slow GPU frame is a clock drop, sample `pp_dpm_sclk` (the current clock has a `*`)
  during the run.
