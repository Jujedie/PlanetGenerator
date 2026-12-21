#[compute]
#version 450

// ============================================================================
// OCEAN LEVEL ADJUST - ratio océan exact (lot L1)
// ============================================================================
// Deux modes, sur la GeoTexture produite par base_elevation.glsl :
// - mode 0 : histogramme des altitudes (R) sur [hist_min, hist_max]. La phase
//   en déduit sur le CPU l'altitude t telle que la part demandée des cellules
//   soit strictement sous t. La grille est équivalente : une part de cellules
//   est une part de surface.
// - mode 1 : remappe les altitudes par une fonction strictement croissante f
//   telle que f(t) = sea_level (lot L9). Les cellules au-dessus de t sont
//   décalées de `shift` (= sea_level - t) ; sous t, le décalage s'atténue
//   jusqu'à zéro sur `blend_depth` mètres, si bien que la bathymétrie
//   profonde est conservée (le décalage uniforme de L1 remontait tous les
//   fonds marins). La fonction étant croissante, la part de cellules sous
//   le niveau de la mer reste exactement celle demandée. blend_depth >= 3 |shift|
//   garantit une pente >= 0,5. La colonne d'eau (A) est recalculée.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform image2D geo_texture;

layout(set = 0, binding = 1, std430) buffer HeightHistogram {
    uint bins[];
} height_histogram;

layout(push_constant, std430) uniform Params {
    uint mode;
    uint width;
    uint height;
    uint bin_count;
    float hist_min;
    float hist_max;
    float shift;
    float sea_level;
    float threshold;
    float blend_depth;
    float _pad0;
    float _pad1;
} params;

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);

    if (params.mode == 0u) {
        float t = (geo.r - params.hist_min) / (params.hist_max - params.hist_min);
        uint bin = uint(clamp(t * float(params.bin_count), 0.0, float(params.bin_count - 1u)));
        atomicAdd(height_histogram.bins[bin], 1u);
        return;
    }

    float w = 1.0;
    if (geo.r < params.threshold) {
        w = smoothstep(params.threshold - params.blend_depth, params.threshold, geo.r);
    }
    geo.r += params.shift * w;
    geo.a = max(0.0, params.sea_level - geo.r);
    imageStore(geo_texture, pixel, geo);
}
