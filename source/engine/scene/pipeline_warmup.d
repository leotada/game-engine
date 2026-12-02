/// Pipeline variant keys and on-demand creation reports of `Scene3DTextured`.
///
/// Every render pipeline a scene draw needs is named by a `PipelineKey`. When
/// one is built during a frame (not during a warmup), the scene logs a warning
/// with the key and calls `Scene3DTextured.onPipelineCreated`, so a game can
/// see which variant escaped its loading-screen warmup.
module engine.scene.pipeline_warmup;

@safe:

import engine.gpu.pipeline : BlendMode, RenderState;

/// What a `PipelineKey` builds.
enum PipelineKind : ubyte {
    /// Color pass of a mesh: surface shader x render state x layout x vertex color.
    color,
    /// The stock shadow pipelines of a scene (built together, once).
    shadowBase,
    /// Alpha-masked shadow caster (stock shadow shader).
    shadowMasked,
    /// Shadow caster running a surface shader's `displace` hook.
    shadowDisplaced,
    /// Batched shadow casters of a surface shader (`vs_shadow_table`, GPU-culled static buffers).
    shadowTable,
    /// The compute pipelines culling GPU-culled static buffers (built together, once).
    staticCull,
}

/// Vertex layout of a pipeline.
enum MeshLayout : ubyte {
    stride32, /// position, normal, uv
    stride48, /// plus tangent
    skinned,  /// stride 80, joints and weights
}

/// One render pipeline of a `Scene3DTextured`. POD.
struct PipelineKey {
    PipelineKind kind;
    MeshLayout layout;
    /// `color`: the mesh has vertex colors.
    bool colored;
    /// Shadow kinds: draws back faces.
    bool doubleSided;
    /// `shadowDisplaced`: the caster is alpha masked.
    bool mask;
    /// Surface shader id (0 = stock shader).
    uint shaderId;
    /// `color`: the full render state the draw resolves to.
    RenderState state;
}

/// Code path of the scene that built a pipeline (`PipelineCreateInfo.site`).
enum CreateSite : ubyte {
    /// Outside a frame and a warmup (e.g. `TerrainRenderer.create`).
    setup,
    /// A `PipelineWarmup` step.
    warmup,
    /// `end` before its passes (GPU culling of static buffers).
    end,
    /// Batches of the opaque pass (`scene.end.opaque`).
    opaque,
    /// Batches of the SSR pass.
    ssr,
    /// Batches of the alpha / transmissive pass.
    alpha,
    /// Batches of the additive pass.
    additive,
    /// Static buffers in the opaque pass.
    opaqueStatic,
    /// SSR materials redrawn before GTAO.
    ssrPrepass,
    /// `renderShadows`.
    shadows,
}

/// Profiler-style name of a `CreateSite` (`"scene.end.opaque"`, `"scene.shadows"`, ...).
string siteName(CreateSite site) pure nothrow @nogc {
    static immutable string[10] names = ["setup", "warmup", "scene.end", "scene.end.opaque", "scene.end.ssr",
        "scene.end.alpha", "scene.end.additive", "scene.end.opaque.static", "scene.end.opaque.ssrPrepass",
        "scene.shadows"];
    return names[site];
}

/// Passed to `Scene3DTextured.onPipelineCreated` after each pipeline the scene builds.
struct PipelineCreateInfo {
    PipelineKey key;
    /// Where it was built (`siteName` gives the profiler-style name).
    CreateSite site;
    /// CPU time of the creation, in milliseconds.
    float ms = 0;
    /// Built by a `PipelineWarmup` step.
    bool duringWarmup;
    /// Built while the scene encoded a frame (`end`, `renderShadows`): a hitch the warmup
    /// missed. These are the ones logged and counted in `RenderStats.pipelinesOnDemand`.
    bool onDemand;
}

/// Hook type of `Scene3DTextured.onPipelineCreated`.
alias PipelineCreatedHook = void function(ref const PipelineCreateInfo info) nothrow @nogc @safe;

/// How a mesh is submitted, which decides the pass and shadow path of its pipelines.
enum WarmupDraw : ubyte {
    /// `draw` / `drawMatrix` / `drawSkinned` batches (instanced meshes, particles, characters).
    batch,
    /// A CPU-culled `StaticInstanceBuffer`.
    staticCpu,
    /// A GPU-culled `StaticInstanceBuffer`.
    staticGpu,
}

/// Maximum terrains one warmup can queue.
enum MAX_WARMUP_TERRAINS = 4;

/// Builds ahead of time the render pipelines a game's meshes, materials, terrain and
/// post effects will need, so draws stop building them mid-frame (a 10-15 ms hitch each).
///
/// The engine derives every variant from the inputs the draws use (material render
/// state, mesh layout and vertex colors, closed meshes, attached decals, GTAO, SSR,
/// shadow batching), so the game lists what it draws, never render states.
///
/// ---
/// PipelineWarmup warm;
/// warm.begin(scene, renderer);       // after setup: decals attached, graphics options applied
/// warm.add(scene, staticBuffer);
/// warm.add(scene, rockMesh, rockMaterial);
/// warm.addSkinned(scene, heroMesh, heroMaterial);
/// warm.add(scene, particleQuad, sparkMaterial);
/// warm.addTerrain(terrainRenderer);
/// warm.addEffects(renderer);         // GTAO, volumetrics, AA and tone map of the current settings
/// while (!warm.step(scene, renderer, 4.0)) {   // ~4 ms of pipeline creation per call
///     drawLoadingScreen(warm.progress);
/// }
/// ---
///
/// Queued pipelines that exist already are skipped, so running the same sequence again
/// after changing the graphics options only builds the new variants.
struct PipelineWarmup {
    import engine.core.podbuf : PodBuffer;
    import engine.gpu.renderer : Renderer;
    import engine.gpu.skinned : SkinnedMesh;
    import engine.graphics.material : Material;
    import engine.graphics.texmesh : TexMesh;
    import engine.scene.scene3d_textured : Scene3DTextured;
    import engine.scene.static_instances : StaticInstanceBuffer;
    import engine.terrain.renderer : TerrainRenderer;

    /// Also queue the shadow pipelines of the meshes added (set before `add`).
    bool shadows = true;

    private enum ItemKind : ubyte { scene, terrain, ambientOcclusion, volumetrics, post, opaqueSnapshot }
    private static struct Item {
        ItemKind kind;
        ubyte terrain;
        PipelineKey key;
    }

    private PodBuffer!Item items;
    private size_t done_;
    private ubyte aoPass;
    private bool ssrAo;
    private bool needSnapshot;
    private TerrainRenderer*[MAX_WARMUP_TERRAINS] terrains;
    private uint terrainCount;

    @disable this(this);

    ~this() nothrow @nogc { items.release(); }

    /// Start a warmup: drop what is queued and read the renderer settings the frames will
    /// use (GTAO on, which materials it covers, SSR). Call after the scene is set up.
    void begin(ref Scene3DTextured scene, ref Renderer renderer) nothrow @nogc {
        items.clear();
        done_ = 0;
        terrainCount = 0;
        needSnapshot = false;
        immutable ao = renderer.aoAvailable;
        aoPass = !ao ? 0 : renderer.ambientOcclusion.treatDefaultBlendAsOpaque ? 2 : 1;
        ssrAo = ao && renderer.ambientOcclusion.ssrMaterials;
    }

    /// Queue the pipelines of `material` drawn on `mesh` with `draw` / `drawMatrix`
    /// (instanced batches and particles).
    void add(ref Scene3DTextured scene, ref const TexMesh mesh, ref const Material material) nothrow @nogc {
        addMaterial(scene, material, mesh.vertexStride == 48 ? MeshLayout.stride48 : MeshLayout.stride32,
                    mesh.closed, mesh.hasVertexColors, WarmupDraw.batch);
    }

    /// Queue the pipelines of `material` drawn on `mesh` with `drawSkinned`.
    void addSkinned(ref Scene3DTextured scene, ref const SkinnedMesh mesh, ref const Material material) nothrow @nogc {
        addMaterial(scene, material, MeshLayout.skinned, false, mesh.hasVertexColors, WarmupDraw.batch);
    }

    /// Queue the pipelines of every (mesh, material) group of a static buffer.
    void add(ref Scene3DTextured scene, ref const StaticInstanceBuffer buffer) nothrow @nogc @trusted {
        immutable draw = buffer.gpuCulled ? WarmupDraw.staticGpu : WarmupDraw.staticCpu;
        foreach (ref g; buffer.groups) {
            if (g.mesh >= buffer.meshes.length || g.material >= buffer.materials.length) continue;
            auto mesh = buffer.meshes[g.mesh];
            auto mat = buffer.materials[g.material];
            if (mesh is null || mat is null) continue;
            addMaterial(scene, *mat, mesh.vertexStride == 48 ? MeshLayout.stride48 : MeshLayout.stride32,
                        mesh.closed, mesh.hasVertexColors, draw);
        }
    }

    /// Queue the color pipeline the terrain draws with (it must stay alive until the
    /// warmup ends, and be attached to its scene).
    void addTerrain(ref TerrainRenderer terrain) nothrow @nogc @trusted {
        if (terrain.mainPipeReady(aoPass != 0)) return;
        foreach (i; 0 .. terrainCount) if (terrains[i] is &terrain) return;
        if (terrainCount >= MAX_WARMUP_TERRAINS) {
            terrain.prewarm(aoPass != 0); // no slot left: build it now
            return;
        }
        terrains[terrainCount] = &terrain;
        Item it;
        it.kind = ItemKind.terrain;
        it.terrain = cast(ubyte) terrainCount++;
        items.put(it);
    }

    /// Queue the passes the current renderer settings run: GTAO, volumetric light,
    /// tone map / auto exposure / AA / sharpening, and the opaque snapshot when a
    /// material added reads it (SSR, transmissive, soft) or `snapshot` is set
    /// (water, custom passes). Call after the `add` calls.
    void addEffects(ref Renderer renderer, bool snapshot = false) nothrow @nogc {
        if (renderer.aoAvailable && !renderer.ambientOcclusionPrewarmed) queue(ItemKind.ambientOcclusion);
        if (renderer.volumetricsAvailable && !renderer.volumetricsPrewarmed) queue(ItemKind.volumetrics);
        if (!renderer.postPrewarmed) queue(ItemKind.post);
        if ((snapshot || needSnapshot) && !renderer.opaqueSnapshotPrewarmed) queue(ItemKind.opaqueSnapshot);
    }

    /// Build queued pipelines for about `budgetMs` (at least one per call). Returns true
    /// when the queue is empty. `scene` and `renderer` must be the ones given to `begin`.
    bool step(ref Scene3DTextured scene, ref Renderer renderer, double budgetMs) @trusted {
        import core.time : MonoTime;
        immutable t0 = MonoTime.currTime;
        while (done_ < items.length) {
            run(scene, renderer, items[done_]);
            done_++;
            if ((MonoTime.currTime - t0).total!"usecs" >= budgetMs * 1000.0) break;
        }
        return done;
    }

    /// Build everything queued now.
    void finish(ref Scene3DTextured scene, ref Renderer renderer) {
        while (!step(scene, renderer, double.infinity)) {}
    }

    /// No queued step is left.
    bool done() const nothrow @nogc { return done_ >= items.length; }

    /// Steps done over steps queued, 0..1 (1 when nothing was queued).
    float progress() const nothrow @nogc {
        return items.length == 0 ? 1.0f : cast(float) done_ / cast(float) items.length;
    }

    /// Steps queued since `begin` (each builds one pipeline or one effect's pipelines).
    size_t total() const nothrow @nogc { return items.length; }

    /// Steps done.
    size_t completed() const nothrow @nogc { return done_; }

    private void addMaterial(ref Scene3DTextured scene, ref const Material material, MeshLayout layout,
                             bool closed, bool colored, WarmupDraw draw) nothrow @nogc {
        if (material.ssr || material.transmissive || material.soft) needSnapshot = true;
        scene.warmupKeys(material, layout, closed, colored, draw, aoPass, ssrAo, shadows,
            (PipelineKey k) nothrow @nogc @safe { queueKey(scene, k); });
    }

    private void queueKey(ref Scene3DTextured scene, PipelineKey key) nothrow @nogc {
        if (scene.pipelineReady(key)) return;
        foreach (ref it; items[])
            if (it.kind == ItemKind.scene && it.key == key) return;
        Item it;
        it.kind = ItemKind.scene;
        it.key = key;
        items.put(it);
    }

    private void queue(ItemKind kind) nothrow @nogc {
        foreach (ref it; items[]) if (it.kind == kind) return;
        Item it;
        it.kind = kind;
        items.put(it);
    }

    private void run(ref Scene3DTextured scene, ref Renderer renderer, ref const Item it) @trusted {
        final switch (it.kind) {
            case ItemKind.scene:
                scene.warmPipeline(it.key);
                break;
            case ItemKind.terrain:
                terrains[it.terrain].prewarm(aoPass != 0);
                break;
            case ItemKind.ambientOcclusion:
                renderer.prewarmAmbientOcclusion();
                break;
            case ItemKind.volumetrics:
                renderer.prewarmVolumetrics(scene.frameLayout());
                break;
            case ItemKind.post:
                renderer.prewarmPost();
                break;
            case ItemKind.opaqueSnapshot:
                renderer.prewarmOpaqueSnapshot();
                break;
        }
    }
}

/// Human-readable form of `key` written into `buf`, e.g.
/// `color shader=3 layout=48 colored=0 blend=opaque depthWrite=1 doubleSided=0 mask=0 ao=1 ...`.
/// Truncated to `buf.length`.
char[] describe(ref const PipelineKey key, return scope char[] buf) nothrow @nogc {
    size_t n = 0;
    void put(scope const(char)[] s) nothrow @nogc {
        foreach (c; s) {
            if (n >= buf.length) return;
            buf[n++] = c;
        }
    }
    void putUint(ulong v) nothrow @nogc {
        char[20] tmp;
        size_t i = tmp.length;
        do { tmp[--i] = cast(char)('0' + v % 10); v /= 10; } while (v != 0);
        put(tmp[i .. $]);
    }
    void flag(string name, bool v) nothrow @nogc {
        put(" ");
        put(name);
        put(v ? "=1" : "=0");
    }
    static immutable string[6] kinds = ["color", "shadow", "shadowMasked", "shadowDisplaced", "shadowTable",
                                        "staticCull"];
    static immutable string[3] layouts = ["32", "48", "skinned"];
    static immutable string[3] blends = ["alpha", "additive", "opaque"];
    put(kinds[key.kind]);
    if (key.kind == PipelineKind.shadowBase || key.kind == PipelineKind.staticCull) return buf[0 .. n];
    put(" shader=");
    putUint(key.shaderId);
    put(" layout=");
    put(layouts[key.layout]);
    if (key.kind != PipelineKind.color) {
        flag("doubleSided", key.doubleSided);
        if (key.kind == PipelineKind.shadowDisplaced) flag("mask", key.mask);
        return buf[0 .. n];
    }
    flag("colored", key.colored);
    put(" blend=");
    put(blends[key.state.blend]);
    flag("depthWrite", key.state.depthWrite);
    flag("doubleSided", key.state.doubleSided);
    flag("mask", key.state.alphaMask);
    flag("ao", key.state.ambientAlpha);
    flag("depthEqual", key.state.depthEqual);
    flag("decals", key.state.decals);
    flag("parallax", key.state.decalParallax);
    flag("sprite", key.state.sprite);
    flag("normalXy", key.state.normalXy);
    put(" thin=");
    putUint(key.state.thin);
    return buf[0 .. n];
}

@("pipelineWarmup.describe") unittest {
    PipelineKey k;
    k.shaderId = 3;
    k.layout = MeshLayout.stride48;
    k.state.blend = BlendMode.opaque;
    k.state.ambientAlpha = true;
    k.state.decals = true;
    char[256] buf;
    auto s = describe(k, buf[]);
    assert(s == "color shader=3 layout=48 colored=0 blend=opaque depthWrite=1 doubleSided=0 mask=0 ao=1"
        ~ " depthEqual=0 decals=1 parallax=0 sprite=0 normalXy=0 thin=0");

    PipelineKey m;
    m.kind = PipelineKind.shadowDisplaced;
    m.shaderId = 2;
    m.doubleSided = true;
    m.mask = true;
    assert(describe(m, buf[]) == "shadowDisplaced shader=2 layout=32 doubleSided=1 mask=1");

    char[8] small;
    assert(describe(k, small[]) == "color sh");
}
