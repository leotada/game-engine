/// Pure-CPU OpenPBR Surface v1.1 parameter block and material bitflags.
/// Separated from `engine.graphics.material` so CLI tools and preset tables
/// can share `MaterialParams` without pulling in GPU/WGPU dependencies.
module engine.graphics.material_params;

import engine.core.pod : isPod;

@safe:

/// Bit flags controlling which optional maps contribute in the fragment shader.
enum MaterialFlags : uint {
    none               = 0,
    metallicRoughness  = 1 << 0,
    normal             = 1 << 1,
    occlusion          = 1 << 2,
    emissive           = 1 << 3,
    /// Wave-contact wet marks inside water bodies whose wetline is enabled
    /// (`engine.water`, shared wave data at frame binding 10). Rocks, piers
    /// and banks that waves wash over should set it. Bit 5 is reserved
    /// (formerly `waterRiverMode`; the wave set now comes from the body).
    waterWetCaustics   = 1 << 4,
    /// Skip all lighting: output = base color × tint + emission.
    unlit              = 1 << 6,
    /// Per-pixel coat weight (R) & coat roughness (G) map (`coatMap`, binding 8).
    coat               = 1 << 7,
    /// Tangent-space coat normal map (`coatNormalMap`, binding 9).
    coatNormal         = 1 << 8,
    /// Per-pixel fuzz color (RGB) & fuzz roughness (A) map (`fuzzMap`, binding 10).
    fuzz               = 1 << 9,
    /// Per-pixel anisotropy direction (RG) & strength (B) in `anisoFilmMap` (binding 11).
    anisotropy         = 1 << 10,
    /// Per-pixel thin-film thickness multiplier in `anisoFilmMap.a` (binding 11).
    thinFilm           = 1 << 11,
    /// Per-pixel transmission weight (R) & volume thickness (G) (`transmissionMap`, binding 12).
    transmission       = 1 << 12,
    /// OpenPBR `geometry_thin_walled`: back-face diffuse transmission for foliage/cloth/paper.
    thinWalled         = 1 << 13,
    /// Per-pixel subsurface / diffuse-transmission weight in `transmissionMap.b` (binding 12).
    subsurface         = 1 << 14,
    /// Opt-in per-material Screen-Space Reflections (`OPBR-9`).
    ssr                = 1 << 15,
    /// Raise the roughness where the vertex normal turns fast on screen
    /// (specular antialiasing of curved and distant geometry).
    geometricSpecularAa = 1 << 16,
    /// Fade where the surface comes within `softDistance` in front of the opaque
    /// scene. Alpha and additive materials only.
    soft               = 1 << 17,
    /// Particle lighting: wrapped diffuse (`lightWrap`) from the sun, the clustered
    /// lights and the ambient, with shadows, on a ball normal (or `normal` map).
    /// Ignored with `unlit`.
    litParticle        = 1 << 18,
    /// Albedo, normal and emissive maps are atlases of `flipbookGrid` frames; the
    /// instance `custom.w` holds the frame (and is no longer the rain shelter).
    flipbook           = 1 << 19,
    /// The normal map holds X and Y only; Z is rebuilt. Set by `Material.create` for BC5 textures.
    normalXy           = 1 << 20,
    /// Tubes of `thinRadius` never get narrower than `thinPixels` on screen: vertices move along
    /// their normals and coverage drops (dither, or alpha when `RenderState.depthWrite` is off).
    thin               = 1 << 21,
    /// Hex-tiling: albedo, metal-roughness, normal and occlusion are read three times with
    /// random offsets and rotations (`antiTilingRotation`) and blended, so a tiling texture shows
    /// no repetition. For opaque, irregular tiling surfaces (plaster, concrete, ground); patterns on
    /// a grid (bricks, roof tiles, planks) blur at the hexagon edges, use `objectUvOffset` there.
    /// About three times the texture reads of those four maps.
    antiTiling         = 1 << 22,
    /// Each object shifts its UV by up to `objectUvOffset` (picked from its position, no rotation),
    /// so copies of a mesh around the world do not start their textures at the same point. Rows of
    /// bricks or roof tiles stay level; they just start at another height and phase.
    objectUvOffset     = 1 << 23,
    /// With `thinWalled`: keep the full back-face shadow lookup (3×3 PCF across
    /// cascades and the shadow-map thickness). By default a thin wall takes one
    /// filtered shadow tap for its back side and the material thickness.
    fullBackShadow     = 1 << 24,
}

/// Canonical OpenPBR Surface v1.1 + OPBR-6/7/8 uniform block matching WGSL `MaterialParams` (256 bytes = 16 × vec4<f32>).
struct MaterialParams {
    // vec4 [0] (offset 0..16): Base color & weight
    float[3] baseColor = [1.0f, 1.0f, 1.0f];      // openpbr: base_color
    float    baseWeight = 1.0f;                   // openpbr: base_weight [0..1]

    // vec4 [1] (offset 16..32): Base metalness, diffuse roughness, Specular weight & roughness
    float    baseMetalness = 0.0f;                // openpbr: base_metalness [0..1]
    float    baseDiffuseRoughness = 0.0f;         // openpbr: base_diffuse_roughness [0..1]
    float    specularWeight = 1.0f;               // openpbr: specular_weight [0..1]
    float    specularRoughness = 1.0f;            // openpbr: specular_roughness [0..1]

    // vec4 [2] (offset 32..48): Specular color (dielectric tint & F82 conductor edge tint) & IOR
    float[3] specularColor = [1.0f, 1.0f, 1.0f];  // openpbr: specular_color
    float    specularIor = 1.5f;                  // openpbr: specular_ior (1.5 => F0 = 0.04)

    // vec4 [3] (offset 48..64): Specular anisotropy & Coat weight / roughness / IOR
    float    specularAnisotropy = 0.0f;           // openpbr: specular_anisotropy [-1..1]
    float    coatWeight = 0.0f;                   // openpbr: coat_weight [0..1]
    float    coatRoughness = 0.1f;                // openpbr: coat_roughness [0..1]
    float    coatIor = 1.6f;                      // openpbr: coat_ior

    // vec4 [4] (offset 64..80): Coat color & darkening
    float[3] coatColor = [1.0f, 1.0f, 1.0f];      // openpbr: coat_color (absorption transmittance)
    float    coatDarkening = 1.0f;                // openpbr: coat_darkening [0..1]

    // vec4 [5] (offset 80..96): Fuzz (sheen) color & weight
    float[3] fuzzColor = [1.0f, 1.0f, 1.0f];      // openpbr: fuzz_color
    float    fuzzWeight = 0.0f;                   // openpbr: fuzz_weight [0..1]

    // vec4 [6] (offset 96..112): Fuzz roughness & Thin-film iridescence
    float    fuzzRoughness = 0.5f;                // openpbr: fuzz_roughness [0..1]
    float    thinFilmWeight = 0.0f;               // openpbr: thin_film_weight [0..1]
    float    thinFilmThickness = 500.0f;          // openpbr: thin_film_thickness (nanometers)
    float    thinFilmIor = 1.4f;                  // openpbr: thin_film_ior

    // vec4 [7] (offset 112..128): Emission
    float[3] emissionColor = [1.0f, 1.0f, 1.0f];  // openpbr: emission_color
    float    emissionLuminance = 0.0f;            // openpbr: emission_luminance

    // vec4 [8] (offset 128..144): Geometry opacity, flags, anisotropy rotation & thin-film minimum thickness
    float    geometryOpacity = 1.0f;              // openpbr: geometry_opacity [0..1]
    uint     flags = MaterialFlags.none;          // bound texture map bitmask
    float    anisotropyRotation = 0.0f;           // radians (`KHR_materials_anisotropy.anisotropyRotation`)
    float    thinFilmThicknessMin = 300.0f;       // nanometers (`KHR_materials_iridescence.iridescenceThicknessMinimum`)

    // vec4 [9] (offset 144..160): Transmission tint & weight
    float[3] transmissionColor = [1.0f, 1.0f, 1.0f]; // openpbr: transmission_color / volume attenuationColor
    float    transmissionWeight = 0.0f;           // openpbr: transmission_weight [0..1]

    // vec4 [10] (offset 160..176): Volume attenuation depth, dispersion, slab thickness & subsurface weight
    float    transmissionDepth = 0.0f;            // openpbr: transmission_depth (0 = infinite / no Beer-Lambert drop)
    float    transmissionDispersion = 0.0f;       // openpbr: transmission_dispersion (`KHR_materials_dispersion`)
    float    transmissionThickness = 0.0f;        // world-space volume thickness factor (`KHR_materials_volume`)
    float    subsurfaceWeight = 0.0f;             // openpbr: subsurface_weight [0..1]

    // vec4 [11] (offset 176..192): Subsurface scatter color & radius
    float[3] subsurfaceColor = [1.0f, 0.4f, 0.25f]; // openpbr: subsurface_color (mean free path tint)
    float    subsurfaceRadius = 1.0f;             // openpbr: subsurface_radius (mean free path scalar)

    // vec4 [12] (offset 192..208): Subsurface RGB radius scale & scattering anisotropy
    float[3] subsurfaceRadiusScale = [1.0f, 0.35f, 0.15f]; // openpbr: subsurface_radius_scale (RGB MFP)
    float    subsurfaceAnisotropy = 0.0f;         // openpbr: subsurface_scatter_anisotropy [-1..1]

    // vec4 [13] (offset 208..224): Surface options (each is ignored until its feature is enabled)
    float    alphaCutoff = 0.5f;                  // alpha-mask threshold (`RenderState.alphaMask`)
    float    softDistance = 0.0f;                 // soft-particle fade distance in meters (`MaterialFlags.soft`)
    float    thinRadius = 0.0f;                   // world radius of thin tubes (`MaterialFlags.thin`)
    float    thinPixels = 1.0f;                   // smallest drawn width in pixels (`MaterialFlags.thin`)

    // vec4 [14] (offset 224..240): Flipbook atlas
    float[2] flipbookGrid = [1.0f, 1.0f];         // atlas columns, rows (`MaterialFlags.flipbook`)
    float    flipbookBlend = 1.0f;                // 1 = cross-fade consecutive frames, 0 = hard steps
    float    lightWrap = 0.5f;                    // how far diffuse light wraps around (`MaterialFlags.litParticle`)

    // vec4 [15] (offset 240..256): Hex-tiling (`MaterialFlags.antiTiling`)
    float    antiTilingRotation = 1.0f;           // largest random turn, fraction of half a turn (0 = offsets only)
    float    antiTilingContrast = 0.6f;           // 0 = plain blend, 1 = brightest read wins near hexagon edges
    float    objectUvOffset = 16.0f;              // range of the per-object UV shift, in UV units (`MaterialFlags.objectUvOffset`)
    uint     decalChannels = uint.max;            // decals that paint this surface (`DecalStyle.channels`)
}
static assert(MaterialParams.sizeof == 256);
static assert(isPod!MaterialParams);
