/// Per-frame counts of what the engine asked of wgpu: passes, draws, dispatches, pipeline and
/// bind group binds, queue writes and objects created. Use them to correlate the CPU cost of
/// `renderer.submit.finish` (wgpu-core validating the recorded passes) with the frame's load.
///
/// ---
/// auto s = gpuFrameStats();          // the frame last submitted by Renderer.endFrame
/// log("draws %d binds %d writes %d KB", s.draws, s.setBindGroup, s.bufferWriteBytes >> 10);
/// ---
///
/// The counting happens in `bindings.wgpu` (inlined wrappers around the C calls, a thread-local
/// increment each), so every engine and game call made on the render thread is included, also
/// calls made between frames (they land in the next frame). With the profiler on, the main
/// counters are also pushed as `ZoneKind.counter` rows named `gpu.count.*`.
module engine.gpu.frame_stats;

import bindings.wgpu : WgpuCallStats, wgpuCallStats;
import engine.devtools.profiler : profileCount, profilerEnabled;

@safe:

/// Counters of one frame (see `bindings.wgpu.WgpuCallStats` for the fields).
alias GpuFrameStats = WgpuCallStats;

private GpuFrameStats lastFrame; // thread-local, like the counters

/// Counters of the last frame closed by `Renderer.endFrame` (right after its submit).
GpuFrameStats gpuFrameStats() nothrow @nogc { return lastFrame; }

/// Counters accumulated since the last frame closed (the frame being recorded).
GpuFrameStats gpuFrameStatsLive() nothrow @nogc { return wgpuCallStats; }

/// Close a frame: snapshot and clear the counters, push the `gpu.count.*` rows. `Renderer.endFrame`
/// calls it after submitting.
void gpuFrameStatsEndFrame() nothrow @nogc {
    lastFrame = wgpuCallStats;
    wgpuCallStats = GpuFrameStats.init;
    if (!profilerEnabled())
        return;
    alias s = lastFrame;
    profileCount!"gpu.count.renderPasses"(s.renderPasses);
    profileCount!"gpu.count.computePasses"(s.computePasses);
    profileCount!"gpu.count.draws"(s.draws);
    profileCount!"gpu.count.multiDraws"(s.multiDraws);
    profileCount!"gpu.count.multiDrawRecords"(s.multiDrawRecords);
    profileCount!"gpu.count.dispatches"(s.dispatches);
    profileCount!"gpu.count.setPipeline"(s.setPipeline);
    profileCount!"gpu.count.setBindGroup"(s.setBindGroup);
    profileCount!"gpu.count.setBuffer"(s.setBuffer);
    profileCount!"gpu.count.bufferWrites"(s.bufferWrites);
    profileCount!"gpu.count.bufferWriteKB"(s.bufferWriteBytes / 1024.0);
    profileCount!"gpu.count.textureWrites"(s.textureWrites);
    profileCount!"gpu.count.textureWriteKB"(s.textureWriteBytes / 1024.0);
    profileCount!"gpu.count.pipelinesCreated"(s.pipelinesCreated);
    profileCount!"gpu.count.bindGroupsCreated"(s.bindGroupsCreated);
    profileCount!"gpu.count.buffersCreated"(s.buffersCreated);
    profileCount!"gpu.count.texturesCreated"(s.texturesCreated);
}

@("gpuFrameStats.snapshot and profiler counters") unittest {
    import engine.devtools.profiler : enableProfiler, profilerEndFrame, profilerReport, resetProfilerForTests,
        ZoneKind;
    resetProfilerForTests();
    enableProfiler(true);
    scope (exit) enableProfiler(false);
    wgpuCallStats = GpuFrameStats.init;
    wgpuCallStats.draws = 7;
    wgpuCallStats.bufferWriteBytes = 4096;
    gpuFrameStatsEndFrame();
    profilerEndFrame();
    assert(gpuFrameStats().draws == 7 && gpuFrameStatsLive().draws == 0);
    bool draws, kb;
    foreach (r; profilerReport()) {
        if (r.name == "gpu.count.draws") draws = r.kind == ZoneKind.counter && r.meanMs == 7 && r.depth == 0;
        if (r.name == "gpu.count.bufferWriteKB") kb = r.meanMs == 4;
    }
    assert(draws && kb);
}
