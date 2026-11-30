/// Clustered material decals (`engine.graphics.decals`). Decals are culled into
/// the light clusters and change the surface description before it is lit.
/// Requires `common/shadows.wgsl` (frame, `clusterIndexAt`) and the cluster
/// tables. Only explicit-gradient sampling: safe in non-uniform control flow.

struct DecalData {
    model: mat4x4<f32>,
    invModel: mat4x4<f32>,
    tint: vec4<f32>,
    /// x = layer, y = opacity (with fades), z = angle fade start (cos), w = normal strength.
    params: vec4<f32>,
    /// x = roughness, y = metalness, z = wetness response, w = bounding radius.
    params2: vec4<f32>,
    /// x = clear coat removal, y = transmission blocking, z = normal blend.
    params3: vec3<f32>,
    /// Paints surfaces whose channel mask shares a bit.
    channels: u32,
};

@group(0) @binding(16) var<storage, read> decalData: array<DecalData>;
@group(0) @binding(17) var decalAlbedoMaps: texture_2d_array<f32>;
@group(0) @binding(18) var decalNormalMaps: texture_2d_array<f32>;
@group(0) @binding(19) var decalMapSampler: sampler;
@group(0) @binding(20) var decalOrmMaps: texture_2d_array<f32>;

/// Set by the engine on lit, depth-writing surfaces while decals are attached.
override DECALS: bool = false;

/// The parts of a surface a decal changes, before lighting.
struct DecalSurface {
    albedo: vec3<f32>,
    normal: vec3<f32>,
    roughness: f32,
    metalness: f32,
    occlusion: f32,
    /// Clear coat weight.
    coat: f32,
    transmission: f32,
    opacity: f32,
    /// Scales the surface's response to rain.
    wetness: f32,
};

/// `Ng` is the geometric normal, `dPx` / `dPy` the screen derivatives of `P`,
/// `receiver` the channel mask of the surface.
/// The cluster lists decals newest first: composite front to back and stop
/// once the surface is covered.
fn applyDecals(base: DecalSurface, P: vec3<f32>, Ng: vec3<f32>, screenXY: vec2<f32>,
               dPx: vec3<f32>, dPy: vec3<f32>, receiver: u32) -> DecalSurface {
    if (frame.decalCount == 0u || receiver == 0u) {
        return base;
    }
    let rec = clusterGrid[clusterIndexAt(P, screenXY)];
    if (rec.decalCount == 0u) {
        return base;
    }
    let first = rec.offset + rec.pointCount + rec.spotCount;
    var cover = 0.0;
    var albedo = vec3<f32>(0.0);
    var normalAdd = vec3<f32>(0.0);
    var roughness = 0.0;
    var metalness = 0.0;
    var occlusion = 0.0;
    var coatCut = 0.0;
    var transCut = 0.0;
    var wetness = 0.0;
    var flatten = 0.0;
    for (var k = 0u; k < rec.decalCount; k++) {
        let i = clusterLightIndices[first + k];
        if ((decalData[i].channels & receiver) == 0u) {
            continue;
        }
        let inv = decalData[i].invModel;
        let local = (inv * vec4<f32>(P, 1.0)).xyz;
        let a = abs(local);
        if (a.x > 0.5 || a.y > 0.5 || a.z > 0.5) {
            continue;
        }
        let params = decalData[i].params;
        let axisZ = normalize(decalData[i].model[2].xyz);
        let facing = dot(Ng, axisZ);
        let angleFade = smoothstep(params.z, min(params.z + 0.25, 1.0), facing);
        let edge = (1.0 - smoothstep(0.42, 0.5, max(a.x, a.y))) * (1.0 - smoothstep(0.3, 0.5, a.z));
        let tint = decalData[i].tint;
        let uv = vec2<f32>(local.x + 0.5, 0.5 - local.y);
        let gx = (inv * vec4<f32>(dPx, 0.0)).xy * vec2<f32>(1.0, -1.0);
        let gy = (inv * vec4<f32>(dPy, 0.0)).xy * vec2<f32>(1.0, -1.0);
        let layer = i32(params.x);
        let alb = textureSampleGrad(decalAlbedoMaps, decalMapSampler, uv, layer, gx, gy);
        let alpha = clamp(alb.a * tint.a * params.y * angleFade * edge, 0.0, 1.0);
        if (alpha < 0.002) {
            continue;
        }
        let w = alpha * (1.0 - cover);
        let tn = textureSampleGrad(decalNormalMaps, decalMapSampler, uv, layer, gx, gy).xyz * 2.0 - 1.0;
        let orm = textureSampleGrad(decalOrmMaps, decalMapSampler, uv, layer, gx, gy).rgb;
        let axisX = normalize(decalData[i].model[0].xyz);
        let T = normalize(axisX - Ng * dot(axisX, Ng));
        let B = cross(Ng, T);
        normalAdd += (T * tn.x + B * tn.y) * (params.w * w);
        let params2 = decalData[i].params2;
        let params3 = decalData[i].params3;
        albedo += alb.rgb * tint.rgb * w;
        roughness += clamp(params2.x * orm.g, 0.04, 1.0) * w;
        metalness += clamp(params2.y * orm.b, 0.0, 1.0) * w;
        occlusion += orm.r * w;
        coatCut += clamp(params3.x, 0.0, 1.0) * w;
        transCut += clamp(params3.y, 0.0, 1.0) * w;
        wetness += clamp(params2.z, 0.0, 1.0) * w;
        flatten += clamp(params3.z, 0.0, 1.0) * w;
        cover += w;
        if (cover > 0.995) {
            break;
        }
    }
    if (cover <= 0.0) {
        return base;
    }
    let keep = 1.0 - cover;
    var out: DecalSurface;
    out.albedo = base.albedo * keep + albedo;
    out.normal = normalize(mix(base.normal, Ng, flatten) + normalAdd);
    out.roughness = base.roughness * keep + roughness;
    out.metalness = base.metalness * keep + metalness;
    // The cavity stays: a decal only darkens it further.
    out.occlusion = base.occlusion * (keep + occlusion);
    out.coat = base.coat * (1.0 - coatCut);
    out.transmission = base.transmission * (1.0 - transCut);
    out.opacity = mix(base.opacity, 1.0, transCut);
    out.wetness = base.wetness * (keep + wetness);
    return out;
}
