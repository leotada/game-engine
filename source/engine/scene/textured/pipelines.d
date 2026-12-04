/// Pipeline creation, surface-shader cache, warmup keys, and variant management.
module engine.scene.textured.pipelines;

import core.time : MonoTime;

import bindings.wgpu;
import engine.core.log : err, fatal, warn;
import engine.devtools.profiler : profileZone;
import engine.gpu.buffer : createUniformBuffer;
import engine.gpu.pipeline : BlendMode, createSkinnedTexturedDrawPipeline, createSurfacePipelines,
    createTexturedDrawPipeline, FRAME_UNIFORMS_SIZE, reloadTexturedPipeline3D, RenderState, SurfacePipelines;
import engine.gpu.renderer : Renderer;
import engine.gpu.shader : createShaderModule;
import engine.gpu.shaders : composeSurfaceShader, composeSurfaceShadowTableShader, DisplaceKind,
    surfaceDisplaceBatchable, surfaceDisplaceKind, textured3dShaderSource, textured3dSkinnedShaderSource,
    textured3dTangentShaderSource, withVertexColor;
import engine.gpu.shadow : createTexShadowPipeline, SURFACE_SHADOW_LIGHT_BINDING;
import engine.graphics.material : drawsBackFaces, Material;
import engine.scene.pipeline_warmup : CreateSite, describe, MeshLayout, PipelineCreateInfo,
    PipelineKey, PipelineKind, siteName, WarmupDraw;
import engine.scene.textured.state;
import engine.scene.textured.types;

@safe:

package(engine.scene) bool reloadShader(ref Scene3DState s, scope const(char)[] newWgsl) nothrow @nogc {
    if (!reloadTexturedPipeline3D(s.pipeline, s.device, Renderer.sceneFormat(), newWgsl, false)) return false;
    s.coloredShaders[0].setSource(0, newWgsl);
    releaseVariants(s, 0);
    return true;
}

package(engine.scene) bool reloadTangentShader(ref Scene3DState s, scope const(char)[] newWgsl) nothrow @nogc {
    if (!reloadTexturedPipeline3D(s.pipeline, s.device, Renderer.sceneFormat(), newWgsl, true)) return false;
    s.coloredShaders[0].setSource(1, newWgsl);
    releaseVariants(s, 0);
    return true;
}

package(engine.scene) uint createSurfaceShader(ref Scene3DState s, scope const(char)[] surfaceWgsl) @trusted {
    if (s.surfaceShaderCount >= MAX_SURFACE_SHADERS) {
        warn("Surface shader table full (MAX_SURFACE_SHADERS=", MAX_SURFACE_SHADERS, ")");
        return 0;
    }
    auto built = createSurfacePipelines(s.pipeline, s.device, Renderer.sceneFormat(),
        composeSurfaceShader(surfaceWgsl, false), composeSurfaceShader(surfaceWgsl, true));
    if (!built.valid) {
        err("Custom surface shader failed to compile; using the stock PBR shader");
        return 0;
    }
    built.displace = surfaceDisplaceKind(surfaceWgsl);
    buildShadowTableModules(s, built, surfaceWgsl);
    s.surfaceShaders[s.surfaceShaderCount] = built;
    ++s.surfaceShaderCount;
    s.coloredShaders[s.surfaceShaderCount].setSource(0, surfaceWgsl);
    return s.surfaceShaderCount;
}

package(engine.scene) bool reloadSurfaceShader(ref Scene3DState s, uint id, scope const(char)[] surfaceWgsl) @trusted {
    if (id == 0 || id > s.surfaceShaderCount) return false;
    auto built = createSurfacePipelines(s.pipeline, s.device, Renderer.sceneFormat(),
        composeSurfaceShader(surfaceWgsl, false), composeSurfaceShader(surfaceWgsl, true));
    if (!built.valid) return false;
    built.displace = surfaceDisplaceKind(surfaceWgsl);
    buildShadowTableModules(s, built, surfaceWgsl);
    s.surfaceShaders[id - 1].release();
    s.surfaceShaders[id - 1] = built;
    s.coloredShaders[id].setSource(0, surfaceWgsl);
    releaseVariants(s, id);
    return true;
}

package(engine.scene) void buildShadowTableModules(ref Scene3DState s, ref SurfacePipelines built, scope const(char)[] surfaceWgsl) @trusted {
    if (!surfaceDisplaceBatchable(surfaceWgsl)) return;
    built.shadowTableModules[0] = createShaderModule(s.device, composeSurfaceShadowTableShader(surfaceWgsl, false),
        "custom_surface_shadow_table");
    built.shadowTableModules[1] = createShaderModule(s.device, composeSurfaceShadowTableShader(surfaceWgsl, true),
        "custom_surface_shadow_table_tangent");
}

package(engine.scene) void ensureShadowResources(ref Scene3DState s) @trusted {
    if (s.shadowPipeReady) return;
    immutable t0 = MonoTime.currTime;
    s.shadowPipe = createTexShadowPipeline(s.device, s.pipeline.skinBindGroupLayout, s.pipeline.bindGroupLayout);
    notePipelineCreated(s, shadowKey(PipelineKind.shadowBase, 0, MeshLayout.stride32, false), t0);
    s.shadowVpBuf = createUniformBuffer(s.device, MAX_SHADOW_PASS_SLOTS * SHADOW_VP_STRIDE);

    WGPUBindGroupEntry bge;
    bge.binding = 0;
    bge.buffer  = s.shadowVpBuf;
    bge.offset  = 0;
    bge.size    = 64;
    WGPUBindGroupDescriptor bgd;
    bgd.layout     = s.shadowPipe.bindGroupLayout;
    bgd.entryCount = 1;
    bgd.entries    = &bge;
    s.shadowVpBg = wgpuDeviceCreateBindGroup(s.device, &bgd);
    if (s.shadowVpBg is null) fatal("Failed to create scene shadow VP bind group");

    WGPUBindGroupEntry[2] sbe;
    sbe[0].binding = 0;
    sbe[0].buffer  = s.frameUniformBuf;
    sbe[0].size    = FRAME_UNIFORMS_SIZE;
    sbe[1].binding = SURFACE_SHADOW_LIGHT_BINDING;
    sbe[1].buffer  = s.shadowVpBuf;
    sbe[1].size    = 64;
    WGPUBindGroupDescriptor sbd;
    sbd.layout     = s.shadowPipe.surfaceBindGroupLayout;
    sbd.entryCount = 2;
    sbd.entries    = sbe.ptr;
    s.shadowSurfaceBg = wgpuDeviceCreateBindGroup(s.device, &sbd);
    if (s.shadowSurfaceBg is null) fatal("Failed to create scene shadow surface bind group");
    s.shadowPipeReady = true;
}

package(engine.scene) WGPURenderPipeline maskedShadowPipeline(ref Scene3DState s, MeshLayout layout, bool doubleSided) nothrow @nogc @trusted {
    if (s.shadowPipe.maskedReady(cast(uint) layout, doubleSided))
        return layout == MeshLayout.skinned ? s.shadowPipe.maskedSkinnedPipelineFor(s.device, doubleSided)
            : s.shadowPipe.maskedPipelineFor(s.device, layout == MeshLayout.stride48 ? 48 : 32, doubleSided);
    immutable t0 = MonoTime.currTime;
    auto p = layout == MeshLayout.skinned ? s.shadowPipe.maskedSkinnedPipelineFor(s.device, doubleSided)
        : s.shadowPipe.maskedPipelineFor(s.device, layout == MeshLayout.stride48 ? 48 : 32, doubleSided);
    if (p !is null) notePipelineCreated(s, shadowKey(PipelineKind.shadowMasked, 0, layout, doubleSided), t0);
    return p;
}

package(engine.scene) PipelineKey shadowKey(PipelineKind kind, uint shaderId, MeshLayout layout, bool doubleSided,
                                            bool mask = false) pure nothrow @nogc {
    PipelineKey k;
    k.kind = kind;
    k.shaderId = shaderId;
    k.layout = layout;
    k.doubleSided = doubleSided;
    k.mask = mask;
    return k;
}

package(engine.scene) void notePipelineCreated(ref Scene3DState s, PipelineKey key, MonoTime t0) nothrow @nogc @trusted {
    PipelineCreateInfo info;
    info.key = key;
    info.site = s.warmingUp ? CreateSite.warmup : s.createSite;
    info.ms = (MonoTime.currTime - t0).total!"usecs" / 1000.0f;
    info.duringWarmup = s.warmingUp;
    info.onDemand = !s.warmingUp && s.createSite != CreateSite.setup;
    if (info.onDemand) {
        s.onDemandPending++;
        s.onDemandTotal++;
        char[256] buf;
        warn("Pipeline created on demand in %s (%.2f ms): %s", siteName(info.site), info.ms,
             describe(key, buf[]));
    }
    if (s.onPipelineCreated !is null) s.onPipelineCreated(info);
}

package(engine.scene) void warmupKeys(ref const Scene3DState s, ref const Material m, MeshLayout layout, bool closed, bool colored,
                                      WarmupDraw draw, ubyte aoPass, bool ssrAo, bool shadows,
                                      scope void delegate(PipelineKey) nothrow @nogc @safe sink) nothrow @nogc {
    PipelineKey k;
    k.kind = PipelineKind.color;
    k.layout = layout;
    k.colored = colored;
    k.shaderId = layout == MeshLayout.skinned || m.surfaceShader > s.surfaceShaderCount ? 0 : m.surfaceShader;
    if (draw == WarmupDraw.staticGpu) sink(shadowKey(PipelineKind.staticCull, 0, MeshLayout.stride32, false));
    if (draw != WarmupDraw.batch) {
        k.state = drawStateWith(s, m, closed, aoPass);
        sink(k);
    } else {
        immutable pass = renderPassOf(m);
        if (pass == 0) {
            k.state = drawStateWith(s, m, closed, aoPass);
            sink(k);
        } else if (pass == 1 && aoPass != 0 && ssrAo && drawStateWith(s, m, false, aoPass).ambientAlpha) {
            k.state = drawStateWith(s, m, closed, aoPass);
            sink(k);
            k.state.depthEqual = true;
            sink(k);
        } else {
            k.state = drawStateWith(s, m, closed, 0);
            sink(k);
        }
    }
    if (!shadows || !m.renderState.depthWrite) return;
    sink(shadowKey(PipelineKind.shadowBase, 0, MeshLayout.stride32, false));
    immutable masked = m.renderState.alphaMask;
    if (layout == MeshLayout.skinned) {
        if (masked) sink(shadowKey(PipelineKind.shadowMasked, 0, layout, m.renderState.doubleSided));
        return;
    }
    immutable ds = drawsBackFaces(m, closed);
    immutable id = m.surfaceShader <= s.surfaceShaderCount ? m.surfaceShader : 0;
    if (draw == WarmupDraw.staticGpu && s.batchShadowCasters && !masked && id != 0 && m.surfaceSlot.valid
            && s.surfaceShaders[id - 1].shadowTableModules[0] !is null) {
        sink(shadowKey(PipelineKind.shadowTable, id, layout, ds));
        return;
    }
    if (id != 0 && s.surfaceShaders[id - 1].displace != DisplaceKind.none)
        sink(shadowKey(PipelineKind.shadowDisplaced, id, layout, ds, masked));
    else if (masked)
        sink(shadowKey(PipelineKind.shadowMasked, 0, layout, ds));
}

package(engine.scene) bool pipelineReady(ref Scene3DState s, ref const PipelineKey key) nothrow @nogc @trusted {
    immutable tangent = key.layout == MeshLayout.stride48;
    final switch (key.kind) {
        case PipelineKind.color:
            if (!key.colored && key.state.isDefault) return true;
            auto v = findVariant(s, key.shaderId, key.state, key.colored, false);
            return v !is null && *variantSlot(*v, key.layout) !is null;
        case PipelineKind.shadowBase:
            return s.shadowPipeReady;
        case PipelineKind.staticCull:
            return s.staticCuller.ready;
        case PipelineKind.shadowMasked:
            return s.shadowPipeReady && s.shadowPipe.maskedReady(key.layout, key.doubleSided);
        case PipelineKind.shadowDisplaced:
        case PipelineKind.shadowTable:
            if (!s.shadowPipeReady || key.shaderId == 0 || key.shaderId > s.surfaceShaderCount) return s.shadowPipeReady;
            auto custom = &s.surfaceShaders[key.shaderId - 1];
            immutable idx = (tangent ? 2u : 0u) + (key.doubleSided ? 1u : 0u);
            if (key.kind == PipelineKind.shadowTable) return custom.shadowTablePipelines[idx] !is null;
            return (key.mask ? custom.shadowMaskPipelines[idx] : custom.shadowPipelines[idx]) !is null;
    }
}

package(engine.scene) RenderState drawState(ref const Scene3DState s, ref const Material m, bool meshClosed = false) nothrow @nogc {
    return drawStateWith(s, m, meshClosed, s.ambientAlphaPass);
}

package(engine.scene) RenderState drawStateWith(ref const Scene3DState s, ref const Material m, bool meshClosed, ubyte aoPass) nothrow @nogc {
    RenderState st = m.renderState;
    st.doubleSided = drawsBackFaces(m, meshClosed);
    st.sprite = m.sprite;
    st.normalXy = m.normalXy;
    st.thin = !m.thin ? 0 : st.depthWrite ? 1 : 2;
    st.decals = s.decalsAttached && !m.sprite && st.depthWrite;
    st.decalParallax = st.decals && s.decalParallax;
    if (aoPass != 0 && !m.transmissive && st.depthWrite
            && (st.blend == BlendMode.opaque || st.alphaMask
                || (st.blend == BlendMode.alpha && aoPass == 2)))
        st.ambientAlpha = true;
    return st;
}

package(engine.scene) RenderState batchState(ref const Scene3DState s, ref const Batch b) nothrow @nogc {
    RenderState st = drawState(s, *b.material, b.mesh !is null && b.mesh.closed);
    if (b.aoPrepass && s.ambientAlphaPass == 0) {
        st.ambientAlpha = true;
        st.depthEqual = true;
    }
    return st;
}

package(engine.scene) WGPURenderPipeline pipelineFor(ref Scene3DState s, uint shaderId, RenderState state, bool tangent, bool colored = false) @trusted {
    return colorPipeline(s, shaderId, state, tangent ? 1 : 0, colored);
}

package(engine.scene) WGPURenderPipeline skinnedPipelineFor(ref Scene3DState s, RenderState state, bool colored = false) @trusted {
    return colorPipeline(s, 0, state, 2, colored);
}

package(engine.scene) WGPURenderPipeline colorPipeline(ref Scene3DState s, uint shaderId, RenderState state, uint layout, bool colored) @trusted {
    if (shaderId > s.surfaceShaderCount || layout == 2) shaderId = 0;
    if (!colored && state.isDefault) return defaultColorPipeline(s, shaderId, layout);
    auto v = findVariant(s, shaderId, state, colored, true);
    if (v is null) {
        if (!s.variantTableFullWarned) {
            warn("Textured pipeline variant table full (", MAX_VARIANTS,
                 "); drawing with a fallback render state");
            s.variantTableFullWarned = true;
        }
        return colored ? colorPipeline(s, shaderId, state, layout, false) : defaultColorPipeline(s, shaderId, layout);
    }
    auto slot = variantSlot(*v, layout);
    if (*slot is null) {
        immutable t0 = MonoTime.currTime;
        {
            auto zc = profileZone!"scene.create.pipeline"();
            *slot = buildColorPipeline(s, shaderId, state, layout, colored);
        }
        PipelineKey key;
        key.kind = PipelineKind.color;
        key.layout = cast(MeshLayout) layout;
        key.colored = colored;
        key.shaderId = shaderId;
        key.state = state;
        notePipelineCreated(s, key, t0);
    }
    return *slot;
}

package(engine.scene) WGPURenderPipeline defaultColorPipeline(ref Scene3DState s, uint shaderId, uint layout) nothrow @nogc {
    if (layout == 2) return s.pipeline.pipelineSkinned;
    if (shaderId == 0) return layout == 1 ? s.pipeline.pipelineTangent : s.pipeline.pipeline;
    auto custom = &s.surfaceShaders[shaderId - 1];
    return layout == 1 ? custom.pipelineTangent : custom.pipeline;
}

package(engine.scene) PipelineVariant* findVariant(return ref Scene3DState s, uint shaderId, RenderState state, bool colored, bool add)
nothrow @nogc @trusted {
    foreach (ref v; s.variants[0 .. s.variantCount])
        if (v.shaderId == shaderId && v.colored == colored && v.state == state) return &v;
    if (!add || s.variantCount >= MAX_VARIANTS) return null;
    auto v = &s.variants[s.variantCount++];
    *v = PipelineVariant(shaderId, state, colored);
    return v;
}

package(engine.scene) WGPURenderPipeline* variantSlot(return ref PipelineVariant v, uint layout) nothrow @nogc {
    return layout == 0 ? &v.pipeline : layout == 1 ? &v.pipelineTangent : &v.pipelineSkinned;
}

package(engine.scene) WGPURenderPipeline buildColorPipeline(ref Scene3DState s, uint shaderId, RenderState state, uint layout, bool colored) @trusted {
    WGPUShaderModule mod;
    if (colored) mod = coloredModule(s, shaderId, layout);
    else if (layout == 2) mod = s.pipeline.shaderModuleSkinned;
    else if (shaderId == 0) mod = layout == 1 ? s.pipeline.shaderModuleTangent : s.pipeline.shaderModule;
    else mod = layout == 1 ? s.surfaceShaders[shaderId - 1].shaderModuleTangent
                           : s.surfaceShaders[shaderId - 1].shaderModule;
    if (mod is null) return null;
    return layout == 2
        ? createSkinnedTexturedDrawPipeline(s.device, mod, s.pipeline.skinnedPipelineLayout,
                                            Renderer.sceneFormat(), state, colored)
        : createTexturedDrawPipeline(s.device, mod, s.pipeline.pipelineLayout, Renderer.sceneFormat(),
                                     layout == 1 ? 48 : 32, layout == 1, state, colored);
}

package(engine.scene) WGPUShaderModule coloredModule(ref Scene3DState s, uint shaderId, uint layout) @trusted {
    auto c = &s.coloredShaders[shaderId];
    if (c.modules[layout] is null) {
        string src;
        if (shaderId != 0) src = composeSurfaceShader(c.source[0][], layout == 1);
        else if (layout == 2) src = textured3dSkinnedShaderSource;
        else if (c.source[layout].length) src = c.source[layout][].idup;
        else src = layout == 1 ? textured3dTangentShaderSource : textured3dShaderSource;
        c.modules[layout] = createShaderModule(s.device, withVertexColor(src), "vertex_color");
    }
    return c.modules[layout];
}

package(engine.scene) void releaseVariants(ref Scene3DState s, uint shaderId) nothrow @nogc @trusted {
    s.coloredShaders[shaderId].releaseModules();
    uint kept = 0;
    foreach (ref v; s.variants[0 .. s.variantCount]) {
        if (v.shaderId == shaderId) {
            if (v.pipeline !is null) wgpuRenderPipelineRelease(v.pipeline);
            if (v.pipelineTangent !is null) wgpuRenderPipelineRelease(v.pipelineTangent);
            if (v.pipelineSkinned !is null) wgpuRenderPipelineRelease(v.pipelineSkinned);
        } else {
            s.variants[kept++] = v;
        }
    }
    s.variantCount = kept;
}
