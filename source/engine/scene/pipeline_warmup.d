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

/// Passed to `Scene3DTextured.onPipelineCreated` after each pipeline the scene builds.
struct PipelineCreateInfo {
    PipelineKey key;
    /// Where it was built: `"scene.end.opaque"`, `"scene.end.opaque.static"`,
    /// `"scene.shadows"`, `"warmup"`, ...
    string site;
    /// CPU time of the creation, in milliseconds.
    float ms = 0;
    /// Built by a warmup (expected) rather than by a draw (a hitch).
    bool duringWarmup;
}

/// Hook type of `Scene3DTextured.onPipelineCreated`.
alias PipelineCreatedHook = void function(ref const PipelineCreateInfo info) nothrow @nogc @safe;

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
    static immutable string[5] kinds = ["color", "shadow", "shadowMasked", "shadowDisplaced", "shadowTable"];
    static immutable string[3] layouts = ["32", "48", "skinned"];
    static immutable string[3] blends = ["alpha", "additive", "opaque"];
    put(kinds[key.kind]);
    if (key.kind == PipelineKind.shadowBase) return buf[0 .. n];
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
