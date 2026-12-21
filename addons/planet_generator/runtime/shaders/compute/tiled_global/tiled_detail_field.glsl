#[compute]
#version 450
// ============================================================================
// DÉTAIL 1 KM² - PASSE A : altitude, eau, climat
// ============================================================================
// mode 0 : histogramme global des altitudes (ratio océan exact).
// mode 1 : écriture de l'altitude décalée de height_shift, du masque d'eau et
//          du climat corrigé du gradient thermique.
//
// Altitude fine = Catmull-Rom de l'altitude macro + bruit fractal dont
// l'amplitude suit le relief local macro (plaines lisses, montagnes rugueuses).
// Le bruit a une moyenne nulle ; le léger décalage height_shift, calculé sur
// l'histogramme de toute la planète, rétablit exactement la part de cellules
// sous le niveau de la mer de la simulation macro.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_common.glslinc"

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D macro_geo;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D macro_climate;
layout(set = 0, binding = 2, r8ui) uniform readonly uimage2D macro_water;
layout(set = 0, binding = 3, r32f) uniform writeonly image2D out_height;
layout(set = 0, binding = 4, r8ui) uniform writeonly uimage2D out_water;
layout(set = 0, binding = 5, rgba32f) uniform writeonly image2D out_climate;
layout(set = 0, binding = 6, std430) buffer Histogram {
    uint bins[];
} histogram;

layout(set = 1, binding = 0, std140) uniform Params {
    uint sample_w; uint sample_h; uint fine_w; uint fine_h;
    int origin_x; int origin_y; uint macro_w; uint macro_h;
    uint factor; uint seed; uint mode; uint hist_bins;
    float radius_km; float sea_level; float height_shift; float hurst;
    float hist_min; float hist_bin_size; float lapse_rate_c_per_m; float relief_gain;
    float land_floor_m; float ocean_floor_m; float pad0; float pad1;
} params;

vec4 load_geo(ivec2 c) { return imageLoad(macro_geo, pg_macro_wrap(c, params.macro_w, params.macro_h)); }
vec4 load_climate(ivec2 c) { return imageLoad(macro_climate, pg_macro_wrap(c, params.macro_w, params.macro_h)); }
uint load_water(ivec2 c) { return imageLoad(macro_water, pg_macro_wrap(c, params.macro_w, params.macro_h)).r; }

float macro_height_cr(vec2 mp) {
    vec2 base = floor(mp);
    vec2 t = mp - base;
    vec4 wx = pg_catmull_rom_weights(t.x);
    vec4 wy = pg_catmull_rom_weights(t.y);
    ivec2 b = ivec2(base);
    float total = 0.0;
    for (int j = 0; j < 4; j++) {
        float row = 0.0;
        for (int i = 0; i < 4; i++) {
            row += wx[i] * load_geo(b + ivec2(i - 1, j - 1)).r;
        }
        total += wy[j] * row;
    }
    return total;
}

vec4 macro_climate_cr(vec2 mp) {
    vec2 base = floor(mp);
    vec2 t = mp - base;
    vec4 wx = pg_catmull_rom_weights(t.x);
    vec4 wy = pg_catmull_rom_weights(t.y);
    ivec2 b = ivec2(base);
    vec4 total = vec4(0.0);
    for (int j = 0; j < 4; j++) {
        vec4 row = vec4(0.0);
        for (int i = 0; i < 4; i++) {
            row += wx[i] * load_climate(b + ivec2(i - 1, j - 1));
        }
        total += wy[j] * row;
    }
    return total;
}

void main() {
    ivec2 local = ivec2(gl_GlobalInvocationID.xy);
    if (local.x >= int(params.sample_w) || local.y >= int(params.sample_h)) {
        return;
    }
    ivec2 cell = pg_wrap_cell(ivec2(params.origin_x, params.origin_y) + local, params.fine_w, params.fine_h);
    vec2 mp = pg_macro_position(cell, params.factor);
    ivec2 m0 = ivec2(floor(mp));

    float base_height = macro_height_cr(mp);

    // Relief local macro : plus grande différence d'altitude avec les quatre
    // voisins de la cellule macro la plus proche.
    ivec2 nearest = ivec2(floor(mp + 0.5));
    float center_h = load_geo(nearest).r;
    float relief = 0.0;
    relief = max(relief, abs(load_geo(nearest + ivec2(1, 0)).r - center_h));
    relief = max(relief, abs(load_geo(nearest + ivec2(-1, 0)).r - center_h));
    relief = max(relief, abs(load_geo(nearest + ivec2(0, 1)).r - center_h));
    relief = max(relief, abs(load_geo(nearest + ivec2(0, -1)).r - center_h));
    bool macro_ocean_here = load_water(nearest) == 1u;
    float floor_m = macro_ocean_here ? params.ocean_floor_m : params.land_floor_m;
    float amplitude = floor_m + params.relief_gain * relief;

    vec3 p_km = pg_fine_sphere_point_km(cell, params.fine_w, params.fine_h, params.radius_km);
    float detail = amplitude * pg_detail_fbm(p_km, params.factor, params.seed ^ 0x5bd1e995u, params.hurst);
    float height = base_height + detail;

    if (params.mode == 0u) {
        float d = height - params.sea_level;
        int bin = int(floor((d - params.hist_min) / params.hist_bin_size));
        bin = clamp(bin, 0, int(params.hist_bins) - 1);
        atomicAdd(histogram.bins[bin], 1u);
        return;
    }

    height -= params.height_shift;

    // Océan : sous le niveau de la mer et au contact d'une cellule macro
    // océanique (l'un des quatre centres qui encadrent la cellule). Les creux
    // intérieurs restent des terres basses ; les lacs viennent de la macro.
    bool near_ocean = false;
    bool near_lake = false;
    float best_lake = 1e9;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            ivec2 corner = m0 + ivec2(i, j);
            uint w = load_water(corner);
            near_ocean = near_ocean || w == 1u;
            if (w == 2u) {
                vec2 delta = mp - vec2(corner);
                best_lake = min(best_lake, dot(delta, delta));
            }
        }
    }
    uint water = 0u;
    if (height < params.sea_level && near_ocean) {
        water = 1u;
    } else if (load_water(nearest) == 2u) {
        // Lac : cellule macro la plus proche lacustre.
        water = 2u;
    }

    vec4 climate = macro_climate_cr(mp);
    if (height > params.sea_level) {
        // Gradient thermique : le relief de détail refroidit les crêtes et
        // réchauffe les fonds de vallée par rapport à la moyenne macro.
        climate.r -= params.lapse_rate_c_per_m * (height - max(base_height, params.sea_level));
    }
    climate.g = max(climate.g, 0.0);

    imageStore(out_height, local, vec4(height, 0.0, 0.0, 0.0));
    imageStore(out_water, local, uvec4(water, 0u, 0u, 0u));
    imageStore(out_climate, local, climate);
}
