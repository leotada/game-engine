/// Material decals (`engine.graphics.decals`). World decals are culled into the
/// light clusters; object decals are listed per target and live in the
/// target's mesh space. Both change the surface description before it is lit.
/// Requires `common/shadows.wgsl` (frame, `clusterIndexAt`) and the cluster
/// tables. Only explicit-gradient sampling: safe in non-uniform control flow.

struct DecalData {
    /// Affine; `model[3].w` holds the bounding radius for the cluster cull.
    model: mat4x4<f32>,
    invModel: mat4x4<f32>,
    tint: vec4<f32>,
    /// x = layer, y = opacity (with fades), z = angle fade start (cos), w = normal strength.
    params: vec4<f32>,
    /// x = roughness, y = metalness, z = wetness response, w = parallax depth along U
    /// (UV units; 0 = no parallax; on a line the shading reads anyway).
    params2: vec4<f32>,
    /// x = clear coat removal, y = transmission blocking, z = normal blend.
    params3: vec3<f32>,
    /// Paints surfaces whose channel mask shares a bit.
    channels: u32,
    /// UV scale (xy) and offset (zw).
    uvXform: vec4<f32>,
    /// x = parallax depth along V (UV units), y = cutout threshold (0 = off), zw = box edge
    /// fade width along X and Y (local units, 0.08 by default; 0 = a hard edge).
    params5: vec4<f32>,
    /// Trail clip in local units: kept where `x + y * local.x <= local.y <= z + w * local.x`
    /// (miter lines through the joints; (-0.5, 0, 0.5, 0) = the whole box).
    params6: vec4<f32>,
};

@group(0) @binding(16) var<storage, read> decalData: array<DecalData>;
@group(0) @binding(17) var decalAlbedoMaps: texture_2d_array<f32>;
@group(0) @binding(18) var decalNormalMaps: texture_2d_array<f32>;
@group(0) @binding(19) var decalMapSampler: sampler;
@group(0) @binding(20) var decalOrmMaps: texture_2d_array<f32>;
/// Object decals of each target (index = target id): first record in `decalData`, count. Newest first.
@group(0) @binding(21) var<storage, read> objectDecalRanges: array<vec2<u32>>;

/// Set by the engine on lit, depth-writing surfaces while decals are attached.
override DECALS: bool = false;
/// Set with `DECALS` when a normal layer holds a height field (alpha < 1):
/// without it the parallax branch is compiled out (it costs ~5% of the decal
/// shading even when no decal uses it).
override DECAL_PARALLAX: bool = false;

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
    /// Output: 1 where a cutout decal opens a hole (the caller discards the
    /// fragment). Pass 0.
    cut: f32,
};

/// The object decals a pixel can receive: those of its instance's target,
/// evaluated in the mesh-local space (the bind pose of a skinned mesh).
struct ObjectDecalInput {
    /// `DecalReceiver.target.id` of the instance; 0 = none.
    targetId: u32,
    /// Mesh-local position, geometric normal, and screen derivatives of the position.
    P: vec3<f32>,
    Ng: vec3<f32>,
    dPx: vec3<f32>,
    dPy: vec3<f32>,
};

/// Running front-to-back composite of the decals over one pixel.
struct DecalAccum {
    cover: f32,
    cut: f32,
    albedo: vec3<f32>,
    normalAdd: vec3<f32>,
    roughness: f32,
    metalness: f32,
    occlusion: f32,
    coatCut: f32,
    transCut: f32,
    wetness: f32,
    flatten: f32,
};

/// World tangent and bitangent of a decal's X and Y axes on the surface, from
/// the screen derivatives of the world position (`wPx`, `wPy`) and of the
/// decal's X and Y coordinates (`sx`, `sy`). Works for a decal in any space.
fn decalSurfaceFrame(Ng: vec3<f32>, wPx: vec3<f32>, wPy: vec3<f32>, sx: vec2<f32>, sy: vec2<f32>) -> mat2x3<f32> {
    // [dP/dX dP/dY] = [wPx wPy] * inverse([sx sy]); only the directions matter.
    let flip = select(1.0, -1.0, sx.x * sy.y - sx.y * sy.x < 0.0);
    let tw = (wPx * sy.y - wPy * sx.y) * flip;
    let bw = (wPy * sx.x - wPx * sy.x) * flip;
    var t = tw - Ng * dot(Ng, tw);
    if (dot(t, t) < 1e-30) {
        // Seen edge-on: any direction in the plane.
        t = cross(Ng, select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), abs(Ng.y) > 0.9));
    }
    t = normalize(t);
    let b = cross(Ng, t);
    return mat2x3<f32>(t, select(b, -b, dot(b, bw) < 0.0));
}

/// Fade towards a box face: 0 inside, 1 at `a` = 0.5, over the last `width`
/// (local units); none when `width` is 0 (a trail joint).
fn decalEdgeRamp(a: f32, width: f32) -> f32 {
    return select(smoothstep(0.5 - width, 0.5, a), 0.0, width <= 0.0);
}

/// Parallax occlusion mapping of one decal: the UV where the view ray through
/// `uv` meets the height field (normal map alpha, 1 = surface, 0 = `depthUv`
/// deep, in UV units per axis). `tb` is the texture frame on the surface (from
/// `decalSurfaceFrame`), `N` the world normal, `V` the unit vector to the eye.
/// Fades out as a texel gets smaller than ~4 pixels (no cost past that).
fn decalParallax(uv: vec2<f32>, layer: i32, gx: vec2<f32>, gy: vec2<f32>, depthUv: vec2<f32>,
                 tb: mat2x3<f32>, N: vec3<f32>, V: vec3<f32>) -> vec2<f32> {
    let dims = vec2<f32>(textureDimensions(decalNormalMaps));
    let texelsPerPixel = max(length(gx * dims), length(gy * dims));
    let fade = 1.0 - smoothstep(4.0, 8.0, texelsPerPixel);
    if (fade <= 0.0) {
        return uv;
    }
    // Grazing views clamp: the shift stays under ~6 depths.
    let vn = max(dot(V, N), 0.15);
    // U runs along the texture X, V against the texture Y.
    let vt = vec2<f32>(dot(V, tb[0]), -dot(V, tb[1]));
    // Shift at the deepest point: the floor seen through `uv` lies away from the eye.
    let full = -vt / vn * depthUv * fade;
    let steps = u32(mix(16.0, 6.0, vn));
    let stepH = 1.0 / f32(steps);
    var rayH = 1.0;
    var cur = uv;
    var h = textureSampleGrad(decalNormalMaps, decalMapSampler, cur, layer, gx, gy).a;
    var prevUv = uv;
    var prevH = h;
    for (var k = 0u; k < steps && h < rayH; k++) {
        prevUv = cur;
        prevH = h;
        rayH -= stepH;
        cur = uv + full * (1.0 - rayH);
        h = textureSampleGrad(decalNormalMaps, decalMapSampler, cur, layer, gx, gy).a;
    }
    if (h >= 1.0) {
        return uv;
    }
    // Secant between the last step above the field and the first below it.
    let below = h - rayH;
    let above = prevH - (rayH + stepH);
    let t = select(0.0, below / (below - above), abs(below - above) > 1e-6);
    return mix(cur, prevUv, clamp(t, 0.0, 1.0));
}

/// Add record `i` under what is already covered. `P`, `Ng`, `dPx`, `dPy` are
/// in the record's space (world, or mesh-local for an object decal); `wP`,
/// `wNg`, `wPx`, `wPy` are the world position, normal and position
/// derivatives. True once the pixel is covered.
fn accumulateDecal(acc: ptr<function, DecalAccum>, i: u32, P: vec3<f32>, Ng: vec3<f32>,
                   dPx: vec3<f32>, dPy: vec3<f32>, wP: vec3<f32>, wNg: vec3<f32>, wPx: vec3<f32>,
                   wPy: vec3<f32>, receiver: u32) -> bool {
    if ((decalData[i].channels & receiver) == 0u) {
        return false;
    }
    let inv = decalData[i].invModel;
    let local = (inv * vec4<f32>(P, 1.0)).xyz;
    let a = abs(local);
    if (a.x > 0.5 || a.y > 0.5 || a.z > 0.5) {
        return false;
    }
    let clip = decalData[i].params6;
    if (local.y < clip.x + clip.y * local.x || local.y > clip.z + clip.w * local.x) {
        return false;
    }
    let params = decalData[i].params;
    let axisZ = normalize(decalData[i].model[2].xyz);
    let facing = dot(Ng, axisZ);
    let angleFade = smoothstep(params.z, min(params.z + 0.25, 1.0), facing);
    let params5 = decalData[i].params5;
    let edge = (1.0 - max(decalEdgeRamp(a.x, params5.z), decalEdgeRamp(a.y, params5.w)))
             * (1.0 - smoothstep(0.3, 0.5, a.z));
    let tint = decalData[i].tint;
    let uvXform = decalData[i].uvXform;
    var uv = vec2<f32>(local.x + 0.5, 0.5 - local.y) * uvXform.xy + uvXform.zw;
    let sx = (inv * vec4<f32>(dPx, 0.0)).xy;
    let sy = (inv * vec4<f32>(dPy, 0.0)).xy;
    let gx = sx * vec2<f32>(1.0, -1.0) * uvXform.xy;
    let gy = sy * vec2<f32>(1.0, -1.0) * uvXform.xy;
    let layer = i32(params.x);
    let params2 = decalData[i].params2;
    if (DECAL_PARALLAX && params2.w > 0.0) {
        let depthUv = vec2<f32>(params2.w, params5.x) * uvXform.xy;
        uv = decalParallax(uv, layer, gx, gy, depthUv, decalSurfaceFrame(wNg, wPx, wPy, sx, sy), wNg,
                           normalize(frame.cameraPos - wP));
    }
    let alb = textureSampleGrad(decalAlbedoMaps, decalMapSampler, uv, layer, gx, gy);
    let alpha = clamp(alb.a * tint.a * params.y * angleFade * edge, 0.0, 1.0);
    if (alpha < 0.002) {
        return false;
    }
    // Cutout: the surface opens where the decal is this opaque.
    if (params5.y > 0.0 && alpha >= params5.y) {
        (*acc).cut = 1.0;
        (*acc).cover = 1.0;
        return true;
    }
    let w = alpha * (1.0 - (*acc).cover);
    let tn = textureSampleGrad(decalNormalMaps, decalMapSampler, uv, layer, gx, gy).xyz * 2.0 - 1.0;
    let orm = textureSampleGrad(decalOrmMaps, decalMapSampler, uv, layer, gx, gy).rgb;
    // The texture's X and Y directions as they lie on the surface.
    let tb = decalSurfaceFrame(wNg, wPx, wPy, sx, sy);
    (*acc).normalAdd += (tb[0] * tn.x + tb[1] * tn.y) * (params.w * w);
    let params3 = decalData[i].params3;
    (*acc).albedo += alb.rgb * tint.rgb * w;
    (*acc).roughness += clamp(params2.x * orm.g, 0.04, 1.0) * w;
    (*acc).metalness += clamp(params2.y * orm.b, 0.0, 1.0) * w;
    (*acc).occlusion += orm.r * w;
    (*acc).coatCut += clamp(params3.x, 0.0, 1.0) * w;
    (*acc).transCut += clamp(params3.y, 0.0, 1.0) * w;
    (*acc).wetness += clamp(params2.z, 0.0, 1.0) * w;
    (*acc).flatten += clamp(params3.z, 0.0, 1.0) * w;
    (*acc).cover += w;
    return (*acc).cover > 0.995;
}

/// `P` is the world position, `Ng` the world geometric normal, `dPx` / `dPy`
/// the screen derivatives of `P`, `receiver` the channel mask of the surface.
/// The object decals of `obj.targetId` composite first, then the world decals
/// of the cluster; each list runs newest first, front to back, and stops once
/// the surface is covered.
fn applyDecalsEx(base: DecalSurface, P: vec3<f32>, Ng: vec3<f32>, screenXY: vec2<f32>,
                 dPx: vec3<f32>, dPy: vec3<f32>, receiver: u32, obj: ObjectDecalInput) -> DecalSurface {
    if (receiver == 0u) {
        return base;
    }
    var acc: DecalAccum;
    var covered = false;
    if (obj.targetId != 0u && obj.targetId < arrayLength(&objectDecalRanges)) {
        let range = objectDecalRanges[obj.targetId];
        let objNg = normalize(obj.Ng);
        for (var k = 0u; k < range.y; k++) {
            if (accumulateDecal(&acc, range.x + k, obj.P, objNg, obj.dPx, obj.dPy, P, Ng, dPx, dPy, receiver)) {
                covered = true;
                break;
            }
        }
    }
    if (!covered && frame.decalCount != 0u) {
        let rec = clusterGrid[clusterIndexAt(P, screenXY)];
        let first = rec.offset + rec.pointCount + rec.spotCount;
        for (var k = 0u; k < rec.decalCount; k++) {
            if (accumulateDecal(&acc, clusterLightIndices[first + k], P, Ng, dPx, dPy, P, Ng, dPx, dPy, receiver)) {
                break;
            }
        }
    }
    if (acc.cover <= 0.0) {
        return base;
    }
    let keep = 1.0 - acc.cover;
    var out: DecalSurface;
    out.albedo = base.albedo * keep + acc.albedo;
    out.normal = normalize(mix(base.normal, Ng, acc.flatten) + acc.normalAdd);
    out.roughness = base.roughness * keep + acc.roughness;
    out.metalness = base.metalness * keep + acc.metalness;
    // The cavity stays: a decal only darkens it further.
    out.occlusion = base.occlusion * (keep + acc.occlusion);
    out.coat = base.coat * (1.0 - acc.coatCut);
    out.transmission = base.transmission * (1.0 - acc.transCut);
    out.opacity = mix(base.opacity, 1.0, acc.transCut);
    out.wetness = base.wetness * (keep + acc.wetness);
    out.cut = acc.cut;
    return out;
}

/// World decals only (terrain, custom hook pipelines): `applyDecalsEx` with no target.
fn applyDecals(base: DecalSurface, P: vec3<f32>, Ng: vec3<f32>, screenXY: vec2<f32>,
               dPx: vec3<f32>, dPy: vec3<f32>, receiver: u32) -> DecalSurface {
    var none: ObjectDecalInput;
    return applyDecalsEx(base, P, Ng, screenXY, dPx, dPy, receiver, none);
}
