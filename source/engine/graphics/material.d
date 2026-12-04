/// Material — PBR metallic-roughness bind group for the textured 3D pipeline.
/// Materials are cheap handles; many can share Texture/Sampler resources.
module engine.graphics.material;

import bindings.wgpu;
import engine.core.pod : isPod;
import engine.gpu.buffer : createUniformBuffer, updateBuffer, destroyBuffer;
import engine.gpu.context : GpuContext;
import engine.graphics.surface_params : SurfaceSlot, allocSurfaceSlot, freeSurfaceSlot, setSurfaceParams,
    surfaceChunkBuffer;
import engine.gpu.pipeline : MATERIAL_BINDING_COUNT, MATERIAL_PARAMS_SIZE, SURFACE_PARAMS_SIZE, RenderState, BlendMode;
import engine.graphics.texture : Texture, Sampler;
import engine.core.log;
public import engine.graphics.material_params : MaterialFlags, MaterialParams;

@safe:

static assert(MaterialParams.sizeof == MATERIAL_PARAMS_SIZE);

/// Whether draws of `m` on a mesh rasterize back faces: double-sided materials
/// do, except on closed meshes (see `Material.drawClosedBackFaces`).
bool drawsBackFaces(ref const Material m, bool meshClosed) pure nothrow @nogc {
    return m.renderState.doubleSided && (!meshClosed || m.drawClosedBackFaces);
}

/// Shared 1×1 fallback textures so every material binds a fixed BGL layout.
struct MaterialDefaults {
    Texture white;       // albedo / AO / coat / fuzz / transmission fallback
    Texture metallicRoughness; // G=1 roughness, B=0 metallic
    Texture flatNormal;  // (0.5, 0.5, 1)
    Texture black;       // emissive fallback
    Texture anisoDefault; // RG=(1, 0.5)->(+1,0) dir, B=1 strength, A=1 thin-film thickness
    bool ready;

    @disable this(this);

    void ensure(ref GpuContext gpu) {
        if (ready) return;
        white = Texture.solid(gpu, 255, 255, 255, 255);
        metallicRoughness = Texture.solid(gpu, 0, 255, 0, 255);
        flatNormal = Texture.solid(gpu, 128, 128, 255, 255);
        black = Texture.solid(gpu, 0, 0, 0, 255);
        anisoDefault = Texture.solid(gpu, 255, 128, 255, 255);
        ready = true;
    }

    void destroy() nothrow @nogc {
        if (!ready) return;
        white.destroy();
        metallicRoughness.destroy();
        flatNormal.destroy();
        black.destroy();
        anisoDefault.destroy();
        ready = false;
    }
}

/// Optional per-pixel OPBR-6/7 layer texture maps passed to `Material.create`.
struct MaterialLayerMaps {
    Texture* coat;         // R=coatWeight, G=coatRoughness
    Texture* coatNormal;   // RGB=tangent-space coat normal
    Texture* fuzz;         // RGB=fuzzColor, A=fuzzRoughness
    Texture* anisoFilm;    // RG=anisoDir, B=anisoStrength, A=thinFilmThickness
    Texture* transmission; // R=transmissionWeight, G=volumeThickness
}

/// Package-level defaults used when optional maps are null.
package(engine) MaterialDefaults gMaterialDefaults;

/// A bindable PBR material: MaterialParams UBO + sampler + albedo (+ optional maps).
struct Material {
    package(engine) WGPUBindGroup bindGroup;
    package(engine) WGPUBuffer paramsBuf;
    /// Slot of this material's `surfaceParams` block (`engine.graphics.surface_params`).
    package(engine) SurfaceSlot surfaceSlot;
    /// Custom surface shader used to draw this material: 0 is the stock PBR
    /// shader, otherwise an id from `Scene3DTextured.createSurfaceShader`.
    uint surfaceShader = 0;
    /// True when the material uses refractive transmission (`transmissionWeight > 0`
    /// or `MaterialFlags.transmission`); routed into the post-snapshot back-to-front pass.
    bool transmissive = false;
    /// True when the material opts into OPBR-9 Screen-Space Reflections (`MaterialFlags.ssr`).
    bool ssr = false;
    /// True when the material fades against the scene depth (`MaterialFlags.soft`).
    bool soft = false;
    /// True when the material uses `soft`, `litParticle` or `flipbook`.
    package(engine) bool sprite = false;
    /// True when the normal map holds X and Y only.
    package(engine) bool normalXy = false;
    /// True for `MaterialFlags.thin`.
    package(engine) bool thin = false;
    /// Blend mode, depth write and culling. Non-default states get their own
    /// pipeline; `Scene3DTextured` draws depth-writing batches first, then
    /// alpha/transmissive batches back to front, then additive batches.
    RenderState renderState;
    /// Double-sided materials skip the back faces of closed meshes
    /// (`TexMesh.closed`), which only show from inside the mesh. Set it to keep
    /// them, e.g. when the camera can enter the mesh.
    bool drawClosedBackFaces = false;
    /// Largest distance (world units) a `displace` / `displaceEx` hook moves a
    /// vertex. GPU culling (`StaticBuildOptions.gpuCull`) grows the bounds by it.
    float displacementBound = 0;

    @disable this(this);

    /// Albedo-only material: metallic=0, roughness=1, baseColorFactor=1, no extra maps.
    static Material create(ref GpuContext gpu,
                           WGPUBindGroupLayout layout,
                           ref Sampler sampler,
                           ref Texture albedo) {
        return create(gpu, layout, sampler, albedo, MaterialParams.init,
                      null, null, null, null);
    }

    /// Full PBR material. Null optional maps bind engine 1×1 defaults.
    /// Set corresponding `MaterialFlags` bits when providing real maps.
    static Material create(ref GpuContext gpu,
                           WGPUBindGroupLayout layout,
                           ref Sampler sampler,
                           ref Texture albedo,
                           MaterialParams params,
                           Texture* metallicRoughness,
                           Texture* normal,
                           Texture* occlusion,
                           Texture* emissive,
                           MaterialLayerMaps layers = MaterialLayerMaps.init) @trusted {
        gMaterialDefaults.ensure(gpu);

        Texture* mr   = metallicRoughness !is null ? metallicRoughness : &gMaterialDefaults.metallicRoughness;
        Texture* nrm  = normal !is null ? normal : &gMaterialDefaults.flatNormal;
        Texture* ao   = occlusion !is null ? occlusion : &gMaterialDefaults.white;
        Texture* em   = emissive !is null ? emissive : &gMaterialDefaults.black;
        Texture* coat = layers.coat !is null ? layers.coat : &gMaterialDefaults.white;
        Texture* cnrm = layers.coatNormal !is null ? layers.coatNormal : &gMaterialDefaults.flatNormal;
        Texture* fz   = layers.fuzz !is null ? layers.fuzz : &gMaterialDefaults.white;
        Texture* af   = layers.anisoFilm !is null ? layers.anisoFilm : &gMaterialDefaults.anisoDefault;
        Texture* tr   = layers.transmission !is null ? layers.transmission : &gMaterialDefaults.white;

        if (nrm.normalXy) params.flags |= MaterialFlags.normalXy;
        Material m;
        m.normalXy = (params.flags & MaterialFlags.normalXy) != 0;
        m.thin = (params.flags & MaterialFlags.thin) != 0;
        m.transmissive = params.transmissionWeight > 0.0f
                      || (params.flags & MaterialFlags.transmission) != 0;
        m.ssr = (params.flags & MaterialFlags.ssr) != 0;
        m.setSpriteFlags(params.flags);
        m.paramsBuf = createUniformBuffer(gpu.getDevice(), MATERIAL_PARAMS_SIZE);
        updateBuffer(gpu.getQueue(), m.paramsBuf, (&params)[0 .. 1]);

        m.surfaceSlot = allocSurfaceSlot(gpu.getDevice());
        if (!m.surfaceSlot.valid) fatal("Failed to allocate the surface parameters of a Material");

        WGPUBindGroupEntry[MATERIAL_BINDING_COUNT] entries;
        entries[0].binding = 0;
        entries[0].buffer  = m.paramsBuf;
        entries[0].offset  = 0;
        entries[0].size    = MATERIAL_PARAMS_SIZE;

        entries[1].binding = 1;
        entries[1].sampler = sampler.sampler;

        entries[2].binding = 2;
        entries[2].textureView = albedo.view;
        entries[3].binding = 3;
        entries[3].textureView = mr.view;
        entries[4].binding = 4;
        entries[4].textureView = nrm.view;
        entries[5].binding = 5;
        entries[5].textureView = ao.view;
        entries[6].binding = 6;
        entries[6].textureView = em.view;

        entries[7].binding = 7;
        entries[7].buffer  = surfaceChunkBuffer(m.surfaceSlot.chunk);
        entries[7].offset  = m.surfaceSlot.offset;
        entries[7].size    = SURFACE_PARAMS_SIZE;

        entries[8].binding  = 8;
        entries[8].textureView = coat.view;
        entries[9].binding  = 9;
        entries[9].textureView = cnrm.view;
        entries[10].binding = 10;
        entries[10].textureView = fz.view;
        entries[11].binding = 11;
        entries[11].textureView = af.view;
        entries[12].binding = 12;
        entries[12].textureView = tr.view;

        WGPUBindGroupDescriptor desc;
        desc.layout     = layout;
        desc.entryCount = MATERIAL_BINDING_COUNT;
        desc.entries    = entries.ptr;

        m.bindGroup = wgpuDeviceCreateBindGroup(gpu.getDevice(), &desc);
        if (m.bindGroup is null) fatal("Failed to create Material bind group");
        return m;
    }

    private void setSpriteFlags(uint flags) nothrow @nogc {
        soft = (flags & MaterialFlags.soft) != 0;
        sprite = (flags & (MaterialFlags.soft | MaterialFlags.litParticle | MaterialFlags.flipbook)) != 0;
    }

    bool valid() const nothrow @nogc { return bindGroup !is null; }

    /// Upload new PBR params to the material UBO (live editor overrides).
    void updateParams(ref GpuContext gpu, MaterialParams params) nothrow @nogc @trusted {
        if (paramsBuf is null) return;
        transmissive = params.transmissionWeight > 0.0f
                    || (params.flags & MaterialFlags.transmission) != 0;
        ssr = (params.flags & MaterialFlags.ssr) != 0;
        setSpriteFlags(params.flags);
        updateBuffer(gpu.getQueue(), paramsBuf, (&params)[0 .. 1]);
    }

    /// Set the 4 × vec4 block a custom surface shader reads as
    /// `surfaceParams.p0 .. p3`. The values reach the GPU with the next
    /// `flushSurfaceParams` (done by `Renderer.endFrame` before the frame is
    /// submitted), in one write shared by every material.
    void updateSurfaceParams(ref GpuContext gpu, in float[16] values) nothrow @nogc @trusted {
        if (bindGroup is null) return;
        setSurfaceParams(surfaceSlot, values);
    }

    void destroy() nothrow @nogc @trusted {
        if (bindGroup !is null) { wgpuBindGroupRelease(bindGroup); bindGroup = null; }
        destroyBuffer(paramsBuf);
        paramsBuf = null;
        freeSurfaceSlot(surfaceSlot);
    }
}
