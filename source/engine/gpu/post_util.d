/// Helpers shared by the fullscreen post passes.
module engine.gpu.post_util;

import bindings.wgpu;
import engine.core.log;

@safe:

package(engine):

/// Owned single-mip render target.
struct TexRT {
    WGPUTexture texture;
    WGPUTextureView view;
    uint width;
    uint height;

    void release() nothrow @nogc @trusted {
        if (view !is null) { wgpuTextureViewRelease(view); view = null; }
        if (texture !is null) { wgpuTextureRelease(texture); texture = null; }
        width = height = 0;
    }
}

/// 2D render target that can also be sampled. `extraUsage` adds usages (storage, copy).
TexRT createRT(WGPUDevice device, uint w, uint h, WGPUTextureFormat fmt,
               WGPUTextureUsage extraUsage = WGPUTextureUsage.none) nothrow @nogc @trusted {
    TexRT rt;
    rt.width = w;
    rt.height = h;
    WGPUTextureDescriptor td;
    td.usage = WGPUTextureUsage.renderAttachment | WGPUTextureUsage.textureBinding | extraUsage;
    td.dimension = WGPUTextureDimension.dim2D;
    td.size = WGPUExtent3D(w, h, 1);
    td.format = fmt;
    td.mipLevelCount = 1;
    td.sampleCount = 1;
    rt.texture = wgpuDeviceCreateTexture(device, &td);
    if (rt.texture is null) fatal("Post RT texture creation failed");
    WGPUTextureViewDescriptor vd;
    vd.format = fmt;
    vd.dimension = WGPUTextureViewDimension.dim2D;
    vd.mipLevelCount = 1;
    vd.arrayLayerCount = 1;
    rt.view = wgpuTextureCreateView(rt.texture, &vd);
    return rt;
}

/// Draw one fullscreen triangle into `target`.
void drawPass(WGPUCommandEncoder encoder, WGPUTextureView target,
                      WGPURenderPipeline pipe, WGPUBindGroup bg, bool clear,
                      WGPUBindGroup bg1 = null) nothrow @nogc @trusted {
    WGPURenderPassColorAttachment ca;
    ca.view = target;
    ca.loadOp = clear ? WGPULoadOp.clear : WGPULoadOp.load;
    ca.storeOp = WGPUStoreOp.store;
    ca.clearValue = WGPUColor(0, 0, 0, 1);
    ca.depthSlice = WGPU_DEPTH_SLICE_UNDEFINED;

    WGPURenderPassDescriptor pd;
    pd.colorAttachmentCount = 1;
    pd.colorAttachments = &ca;
    auto pass = wgpuCommandEncoderBeginRenderPass(encoder, &pd);
    wgpuRenderPassEncoderSetPipeline(pass, pipe);
    wgpuRenderPassEncoderSetBindGroup(pass, 0, bg, 0, null);
    if (bg1 !is null) wgpuRenderPassEncoderSetBindGroup(pass, 1, bg1, 0, null);
    wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    wgpuRenderPassEncoderEnd(pass);
    wgpuRenderPassEncoderRelease(pass);
}

WGPUPipelineLayout makePL(WGPUDevice device, WGPUBindGroupLayout bgl) nothrow @nogc @trusted {
    WGPUPipelineLayoutDescriptor d;
    d.bindGroupLayoutCount = 1;
    d.bindGroupLayouts = &bgl;
    return wgpuDeviceCreatePipelineLayout(device, &d);
}

WGPURenderPipeline tryMakeFSPipeline(
    WGPUDevice device, WGPUPipelineLayout pl, WGPUShaderModule sm,
    WGPUTextureFormat colorFmt, bool additive) nothrow @nogc @trusted {

    WGPUColorTargetState ct;
    ct.format = colorFmt;
    ct.writeMask = WGPUColorWriteMask.all;
    WGPUBlendState blend;
    if (additive) {
        blend.color.operation = WGPUBlendOperation.add;
        blend.color.srcFactor = WGPUBlendFactor.one;
        blend.color.dstFactor = WGPUBlendFactor.one;
        blend.alpha.operation = WGPUBlendOperation.add;
        blend.alpha.srcFactor = WGPUBlendFactor.one;
        blend.alpha.dstFactor = WGPUBlendFactor.one;
        ct.blend = &blend;
    }

    WGPUFragmentState fs;
    fs.module_ = sm;
    fs.entryPoint = wgpuStringView("fs_main");
    fs.targetCount = 1;
    fs.targets = &ct;

    WGPURenderPipelineDescriptor desc;
    desc.layout = pl;
    desc.vertex.module_ = sm;
    desc.vertex.entryPoint = wgpuStringView("vs_main");
    desc.fragment = &fs;
    desc.primitive.topology = WGPUPrimitiveTopology.triangleList;
    desc.multisample.count = 1;
    desc.multisample.mask = ~0u;

    return wgpuDeviceCreateRenderPipeline(device, &desc);
}

WGPURenderPipeline makeFSPipeline(
    WGPUDevice device, WGPUPipelineLayout pl, WGPUShaderModule sm,
    WGPUTextureFormat colorFmt, bool additive) nothrow @nogc @trusted {
    auto pipe = tryMakeFSPipeline(device, pl, sm, colorFmt, additive);
    if (pipe is null) fatal("Failed to create post pipeline");
    return pipe;
}

/// Compute scaled scene render extent (clamped `0.5..1.0`, even alignment, floor 16).
uint scaledRenderExtent(uint extent, float scale) pure nothrow @nogc {
    if (extent == 0) return 0;
    if (scale >= 0.999f || extent <= 16) return extent;
    immutable s = scale < 0.5f ? 0.5f : scale;
    uint v = cast(uint)(extent * s + 0.5f) & ~1u;
    if (v < 16) v = 16;
    return v > extent ? extent : v;
}

/// Blit `src` to `dst` using `blitPipe` and `sampleBGL`.
void blitView(WGPUDevice device, WGPUCommandEncoder encoder, WGPUBindGroupLayout sampleBGL,
              WGPUSampler linearSampler, WGPURenderPipeline blitPipe,
              WGPUTextureView src, WGPUTextureView dst) nothrow @nogc @trusted {
    WGPUBindGroupEntry[2] e;
    e[0].binding = 0; e[0].sampler = linearSampler;
    e[1].binding = 1; e[1].textureView = src;
    WGPUBindGroupDescriptor d;
    d.layout = sampleBGL; d.entryCount = e.length; d.entries = e.ptr;
    auto bg = wgpuDeviceCreateBindGroup(device, &d);
    scope (exit) wgpuBindGroupRelease(bg);
    drawPass(encoder, dst, blitPipe, bg, true);
}

/// Intersect `[pos, pos + size)` with `[0, target)`.
package(engine) void clipSpan(float pos, float size, uint target, out uint start, out uint length) pure nothrow @nogc @safe {
    immutable float lo = pos < 0 ? 0 : pos;
    immutable float end = pos + size;
    immutable float hi = end > target ? target : end;
    if (!(hi > lo)) return;
    start = cast(uint) lo;
    length = cast(uint) hi - start;
}

package(engine) void swizzleCaptureRows(
    const(ubyte)* src, ubyte* dst, uint w, uint h, uint stride, bool bgra
) nothrow @nogc @trusted {
    foreach (y; 0 .. h) {
        foreach (x; 0 .. w) {
            const px = src + y * stride + x * 4;
            auto o = dst + (y * w + x) * 4;
            o[0] = bgra ? px[2] : px[0];
            o[1] = px[1];
            o[2] = bgra ? px[0] : px[2];
            o[3] = 255;
        }
    }
}

@("renderer: the viewport scissor stays inside the target")
@safe pure nothrow @nogc unittest {
    static uint[2] clip(float p, float s, uint t) {
        uint a, b;
        clipSpan(p, s, t, a, b);
        return [a, b];
    }
    assert(clip(0, 100, 100) == [0, 100]);
    assert(clip(-20, 100, 200) == [0, 80]);
    assert(clip(150, 100, 200) == [150, 50]);
    assert(clip(250, 100, 200) == [0, 0]);
    assert(clip(-300, 100, 200) == [0, 0]);
}

@("renderer: scaledRenderExtent clamps and aligns")
@safe pure nothrow @nogc unittest {
    assert(scaledRenderExtent(1366, 1.0f) == 1366);
    assert(scaledRenderExtent(1366, 0.5f) == 682);
    assert(scaledRenderExtent(768, 0.5f) == 384);
    assert(scaledRenderExtent(1280, 0.25f) == 640);
    assert(scaledRenderExtent(20, 0.5f) == 16);
    assert(scaledRenderExtent(0, 0.5f) == 0);
}

@("renderer: headless renderScale 0.5 captures at native size")
@trusted unittest {
    import engine.gpu.context : GpuContext;
    import engine.gpu.renderer : Color, Renderer;
    GpuContext ctx;
    GpuContext.createHeadless(ctx, 128, 72);
    scope (exit) ctx.destroy();
    auto r = Renderer.create(ctx);
    scope (exit) r.destroy();
    r.setRenderScale(0.5f);
    assert(r.sceneWidth() == 64 && r.sceneHeight() == 36);
    assert(r.outputWidth() == 128 && r.outputHeight() == 72);
    r.requestCapture();
    auto f = r.beginFrame(Color(0.1, 0.2, 0.3, 1.0));
    r.endFrame(f);
    uint cw, ch;
    auto px = r.readCapture(cw, ch);
    assert(cw == 128 && ch == 72 && px.length == 128 * 72 * 4);
}
