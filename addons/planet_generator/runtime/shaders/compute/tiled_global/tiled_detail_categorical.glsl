#[compute]
#version 450
// ============================================================================
// DÉTAIL 1 KM² - PASSE C : couches catégorielles et couleur
// ============================================================================
// Biomes, régions, plaques et ressources viennent de la cellule macro la plus
// proche d'une position légèrement déformée par un bruit fractal (frontières
// irrégulières au lieu de blocs k × k). Le choix est restreint aux cellules
// macro de même nature que la cellule fine (terre, océan, lac) pour que les
// biomes et les régions terrestres ou océaniques restent cohérents avec le
// masque d'eau fin. La couleur reprend la carte finale macro, ombrée par le
// relief de détail.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_common.glslinc"

layout(set = 0, binding = 0, r32f) uniform readonly image2D field_height;
layout(set = 0, binding = 1, r8ui) uniform readonly uimage2D final_water;
layout(set = 0, binding = 2, r8ui) uniform readonly uimage2D macro_water;
layout(set = 0, binding = 3, r32ui) uniform readonly uimage2D macro_biome;
layout(set = 0, binding = 4, r32ui) uniform readonly uimage2D macro_region;
layout(set = 0, binding = 5, r32ui) uniform readonly uimage2D macro_ocean_region;
layout(set = 0, binding = 6, rgba32f) uniform readonly image2D macro_plates;
layout(set = 0, binding = 7, rgba8ui) uniform readonly uimage2D macro_resources;
layout(set = 0, binding = 8, rgba8) uniform readonly image2D macro_color;
layout(set = 0, binding = 9, r32ui) uniform writeonly uimage2D out_biome;
layout(set = 0, binding = 10, r32ui) uniform writeonly uimage2D out_region;
layout(set = 0, binding = 11, r32ui) uniform writeonly uimage2D out_ocean_region;
layout(set = 0, binding = 12, r32ui) uniform writeonly uimage2D out_plate;
layout(set = 0, binding = 13, rgba8ui) uniform writeonly uimage2D out_resources;
layout(set = 0, binding = 14, rgba8) uniform writeonly image2D out_color;

layout(set = 1, binding = 0, std140) uniform Params {
    uint sample_w; uint sample_h; uint fine_w; uint fine_h;
    int origin_x; int origin_y; uint macro_w; uint macro_h;
    uint factor; uint seed; uint core_w; uint core_h;
    int crop_x; int crop_y; float radius_km; float warp_amplitude;
    float shade_strength; float pad0; float pad1; float pad2;
} params;

uint macro_water_at(ivec2 m) { return imageLoad(macro_water, pg_macro_wrap(m, params.macro_w, params.macro_h)).r; }

// 0 terre, 1 océan, 2 lac.
bool same_nature(uint fine_water, uint macro_water_value) {
    return fine_water == macro_water_value;
}

float macro_dist2(vec2 p, ivec2 m) {
    vec2 d = p - vec2(m);
    float w = float(params.macro_w);
    d.x = abs(d.x);
    d.x = min(d.x, w - d.x);
    return dot(d, d);
}

void main() {
    ivec2 core = ivec2(gl_GlobalInvocationID.xy);
    if (core.x >= int(params.core_w) || core.y >= int(params.core_h)) {
        return;
    }
    ivec2 s = core + ivec2(params.crop_x, params.crop_y);
    ivec2 cell = pg_wrap_cell(ivec2(params.origin_x, params.origin_y) + s, params.fine_w, params.fine_h);
    uint water = imageLoad(final_water, core).r;

    vec3 p_km = pg_fine_sphere_point_km(cell, params.fine_w, params.fine_h, params.radius_km);
    vec2 warp = vec2(
        pg_detail_fbm(p_km, params.factor, params.seed ^ 0x27d4eb2du, 0.5),
        pg_detail_fbm(p_km, params.factor, params.seed ^ 0x165667b1u, 0.5)
    ) * params.warp_amplitude;
    vec2 mp = pg_macro_position(cell, params.factor) + warp;

    ivec2 nearest = ivec2(floor(mp + 0.5));
    // Cellule macro de même nature la plus proche (5 × 5) ; à défaut, toute
    // cellule d'eau pour une cellule d'eau ; à défaut, la plus proche.
    ivec2 chosen = nearest;
    float best_same = 1e30;
    float best_water = 1e30;
    ivec2 chosen_water = nearest;
    for (int j = -2; j <= 2; j++) {
        for (int i = -2; i <= 2; i++) {
            ivec2 m = nearest + ivec2(i, j);
            if (m.y < 0 || m.y >= int(params.macro_h)) {
                continue;
            }
            uint mw = macro_water_at(m);
            float d = macro_dist2(mp, m);
            if (same_nature(water, mw) && d < best_same) {
                best_same = d;
                chosen = m;
            } else if (water != 0u && mw != 0u && d < best_water) {
                best_water = d;
                chosen_water = m;
            }
        }
    }
    if (best_same >= 1e29 && best_water < 1e29) {
        chosen = chosen_water;
    }
    ivec2 cm = pg_macro_wrap(chosen, params.macro_w, params.macro_h);
    ivec2 nm = pg_macro_wrap(nearest, params.macro_w, params.macro_h);

    uint biome = imageLoad(macro_biome, cm).r;
    uint region = water == 0u ? imageLoad(macro_region, cm).r : 0xFFFFFFFFu;
    uint ocean_region = water != 0u ? imageLoad(macro_ocean_region, cm).r : 0xFFFFFFFFu;
    uint plate = uint(max(imageLoad(macro_plates, nm).r, 0.0) + 0.5);
    uvec4 resources = imageLoad(macro_resources, cm);
    // Couleur : interpolation bilinéaire des quatre centres macro de même
    // nature (sans déformation), pour éviter les blocs k × k ; à défaut, la
    // couleur de la cellule choisie.
    vec2 base_mp = pg_macro_position(cell, params.factor);
    ivec2 m0 = ivec2(floor(base_mp));
    vec2 t = base_mp - vec2(m0);
    vec4 color_sum = vec4(0.0);
    float weight_sum = 0.0;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            ivec2 corner = m0 + ivec2(i, j);
            if (corner.y < 0 || corner.y >= int(params.macro_h)) {
                continue;
            }
            if (!same_nature(water, macro_water_at(corner))) {
                continue;
            }
            float wgt = (i == 0 ? 1.0 - t.x : t.x) * (j == 0 ? 1.0 - t.y : t.y) + 1e-4;
            color_sum += wgt * imageLoad(macro_color, pg_macro_wrap(corner, params.macro_w, params.macro_h));
            weight_sum += wgt;
        }
    }
    vec4 color = weight_sum > 0.0 ? color_sum / weight_sum : imageLoad(macro_color, cm);

    if (water == 0u) {
        // Ombrage du relief de détail, lumière du nord-ouest. Pente en m/km
        // (cellules de 1 km²), forme de cellule prise en compte.
        vec2 shape = pg_cell_shape(cell, params.fine_w, params.fine_h);
        float hl = imageLoad(field_height, s + ivec2(-1, 0)).r;
        float hr = imageLoad(field_height, s + ivec2(1, 0)).r;
        float hu = imageLoad(field_height, s + ivec2(0, s.y > 0 ? -1 : 0)).r;
        float hd = imageLoad(field_height, s + ivec2(0, s.y + 1 < int(params.sample_h) ? 1 : 0)).r;
        float slope_x = (hr - hl) / (2.0 * shape.x);
        float slope_y = (hd - hu) / (2.0 * shape.y);
        float shade = clamp(1.0 + params.shade_strength * (slope_y - slope_x) * 0.001, 0.7, 1.25);
        color.rgb = clamp(color.rgb * shade, 0.0, 1.0);
    }

    imageStore(out_biome, core, uvec4(biome, 0u, 0u, 0u));
    imageStore(out_region, core, uvec4(region, 0u, 0u, 0u));
    imageStore(out_ocean_region, core, uvec4(ocean_region, 0u, 0u, 0u));
    imageStore(out_plate, core, uvec4(plate, 0u, 0u, 0u));
    imageStore(out_resources, core, resources);
    imageStore(out_color, core, color);
}
