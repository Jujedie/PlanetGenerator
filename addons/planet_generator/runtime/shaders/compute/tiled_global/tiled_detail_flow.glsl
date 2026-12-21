#[compute]
#version 450
// ============================================================================
// DÉTAIL 1 KM² - PASSE B : drainage D8 sans puits et flux des rivières
// ============================================================================
// Le réseau de drainage fin reproduit l'arbre de drainage de la simulation
// macro (acyclique, sans puits). Dans une cellule macro X qui se déverse vers
// Y, la rivière est le segment centre(X) -> centre(Y) ; les rivières amont
// arrivent au centre de X par les segments centre(U) -> centre(X). Chaque
// cellule fine de X a une phase :
//   0 sur la bande du segment sortant (cible : centre de Y),
//   1 sur la bande d'un segment entrant (cible : centre de X),
//   2 ailleurs (cible : centre de X).
// Un pas est permis s'il fait baisser strictement (rang macro, phase,
// distance à la cible) : vers une phase inférieure dans X, vers la même phase
// plus près de la cible, ou de la phase 0 vers Y. Tout chemin converge donc
// sur la rivière de sa cellule macro puis suit l'arbre macro : pas de cycle,
// et chaque bassin macro reste un seul bassin à 1 km². Une cellule voisine
// d'une cellule d'eau s'y déverse directement (côtes, rives des lacs).
// Si X est de l'eau ou un exutoire polaire, il n'y a pas de segment sortant.
// Une cellule de terre sans pas permis (centre d'une cellule macro d'eau
// resté émergé) devient un étang ; dans la bande polaire, un exutoire.
// Les bandes de rivière portent le flux macro multiplié par k² (le flux
// s'exprime en km² × précipitation), les autres cellules leur contribution
// locale.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_common.glslinc"

layout(set = 0, binding = 0, r32f) uniform readonly image2D field_height;
layout(set = 0, binding = 1, r8ui) uniform readonly uimage2D field_water;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D field_climate;
layout(set = 0, binding = 3, r8ui) uniform readonly uimage2D macro_flow;
layout(set = 0, binding = 4, r32f) uniform readonly image2D macro_flux;
layout(set = 0, binding = 5, r8ui) uniform readonly uimage2D macro_water;
layout(set = 0, binding = 6, r8ui) uniform writeonly uimage2D out_flow;
layout(set = 0, binding = 7, r32f) uniform writeonly image2D out_flux;
layout(set = 0, binding = 8, r8ui) uniform writeonly uimage2D out_water;

layout(set = 1, binding = 0, std140) uniform Params {
    uint sample_w; uint sample_h; uint fine_w; uint fine_h;
    int origin_x; int origin_y; uint macro_w; uint macro_h;
    uint factor; uint core_w; uint core_h; uint polar_rows;
    int crop_x; int crop_y; float precip_scale; float river_half_width;
} params;

uint macro_flow_at(ivec2 m) { return imageLoad(macro_flow, pg_macro_wrap(m, params.macro_w, params.macro_h)).r; }
uint macro_water_at(ivec2 m) { return imageLoad(macro_water, pg_macro_wrap(m, params.macro_w, params.macro_h)).r; }
float macro_flux_at(ivec2 m) { return imageLoad(macro_flux, pg_macro_wrap(m, params.macro_w, params.macro_h)).r; }

// Centre d'une cellule macro en coordonnées de cellules fines.
vec2 macro_center_fine(ivec2 m) {
    return (vec2(m) + 0.5) * float(params.factor) - 0.5;
}

// Distance au carré entre une cellule fine et un point, avec bouclage en x.
float wrapped_dist2(ivec2 cell, vec2 target) {
    float dx = abs(float(cell.x) - target.x);
    dx = min(dx, float(params.fine_w) - dx);
    float dy = float(cell.y) - target.y;
    return dx * dx + dy * dy;
}

// Distance au carré d'une cellule fine au segment [a, b] (bouclage en x).
float segment_dist2(ivec2 cell, vec2 a, vec2 b) {
    float w = float(params.fine_w);
    vec2 p = vec2(cell);
    // Ramener a et b près de p en x.
    a.x += w * round((p.x - a.x) / w);
    b.x += w * round((a.x - b.x) / w);
    vec2 ab = b - a;
    float t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-6), 0.0, 1.0);
    vec2 q = a + ab * t;
    return dot(p - q, p - q);
}

ivec2 macro_of(ivec2 fine) {
    return ivec2(fine.x / int(params.factor), fine.y / int(params.factor));
}

bool is_polar_outlet(ivec2 m) {
    return m.y < int(params.polar_rows) || m.y >= int(params.macro_h) - int(params.polar_rows);
}

void main() {
    ivec2 core = ivec2(gl_GlobalInvocationID.xy);
    if (core.x >= int(params.core_w) || core.y >= int(params.core_h)) {
        return;
    }
    ivec2 s = core + ivec2(params.crop_x, params.crop_y);
    ivec2 cell = pg_wrap_cell(ivec2(params.origin_x, params.origin_y) + s, params.fine_w, params.fine_h);
    uint water = imageLoad(field_water, s).r;
    vec4 climate = imageLoad(field_climate, s);
    ivec2 m = macro_of(cell);

    if (water != 0u) {
        imageStore(out_flow, core, uvec4(PG_NO_FLOW, 0u, 0u, 0u));
        imageStore(out_flux, core, vec4(0.0));
        imageStore(out_water, core, uvec4(water, 0u, 0u, 0u));
        return;
    }

    // 1. Eau voisine : la plus basse (premier indice D8 en cas d'égalité).
    uint direction = PG_NO_FLOW;
    float best_height = 1e30;
    for (int i = 0; i < 8; i++) {
        ivec2 ns = s + ivec2(PG_D8_DX[i], PG_D8_DY[i]);
        if (ns.y < 0 || ns.y >= int(params.sample_h) || ns.x < 0 || ns.x >= int(params.sample_w)) {
            continue;
        }
        if (imageLoad(field_water, ns).r != 0u) {
            float nh = imageLoad(field_height, ns).r;
            if (nh < best_height) {
                best_height = nh;
                direction = uint(i);
            }
        }
    }

    // Arbre macro : aval Y et amonts U de la cellule macro X.
    uint mflow = macro_flow_at(m);
    bool macro_terminal = macro_water_at(m) != 0u || mflow > 7u;
    ivec2 down_macro = m;
    if (!macro_terminal) {
        down_macro = pg_macro_wrap(m + ivec2(PG_D8_DX[mflow], PG_D8_DY[mflow]), params.macro_w, params.macro_h);
    }
    vec2 own_center = macro_center_fine(m);
    vec2 down_center = macro_center_fine(down_macro);
    ivec2 upstream[8];
    int upstream_count = 0;
    for (int i = 0; i < 8; i++) {
        ivec2 u = pg_macro_wrap(m + ivec2(PG_D8_DX[i], PG_D8_DY[i]), params.macro_w, params.macro_h);
        uint uflow = macro_flow_at(u);
        if (uflow > 7u || macro_water_at(u) != 0u) {
            continue;
        }
        ivec2 d = pg_macro_wrap(u + ivec2(PG_D8_DX[uflow], PG_D8_DY[uflow]), params.macro_w, params.macro_h);
        if (d == m) {
            upstream[upstream_count] = u;
            upstream_count++;
        }
    }
    float half_width2 = params.river_half_width * params.river_half_width;

    int own_phase = 2;
    if (!macro_terminal && segment_dist2(cell, own_center, down_center) <= half_width2) {
        own_phase = 0;
    } else {
        for (int i = 0; i < upstream_count; i++) {
            if (segment_dist2(cell, macro_center_fine(upstream[i]), own_center) <= half_width2) {
                own_phase = 1;
                break;
            }
        }
    }
    float own_dist = wrapped_dist2(cell, own_phase == 0 ? down_center : own_center);

    if (direction == PG_NO_FLOW) {
        float best = 1e30;
        for (int i = 0; i < 8; i++) {
            ivec2 n = cell + ivec2(PG_D8_DX[i], PG_D8_DY[i]);
            if (n.y < 0 || n.y >= int(params.fine_h)) {
                continue;
            }
            n = pg_wrap_cell(n, params.fine_w, params.fine_h);
            ivec2 nm = macro_of(n);
            float score = 1e30;
            if (nm == m) {
                int phase = 2;
                if (!macro_terminal && segment_dist2(n, own_center, down_center) <= half_width2) {
                    phase = 0;
                } else {
                    for (int j = 0; j < upstream_count; j++) {
                        if (segment_dist2(n, macro_center_fine(upstream[j]), own_center) <= half_width2) {
                            phase = 1;
                            break;
                        }
                    }
                }
                float d = wrapped_dist2(n, phase == 0 ? down_center : own_center);
                if (phase < own_phase || (phase == own_phase && d < own_dist)) {
                    score = float(phase) * 1e7 + d;
                }
            } else if (!macro_terminal && own_phase == 0 && nm == down_macro) {
                score = wrapped_dist2(n, down_center) - 1e7;
            }
            if (score < best) {
                best = score;
                direction = uint(i);
            }
        }
    }

    if (direction == PG_NO_FLOW && !(mflow > 7u && macro_water_at(m) == 0u && is_polar_outlet(m))) {
        // Centre d'une cellule macro d'eau resté émergé : étang d'eau douce.
        water = 2u;
    }

    // Flux : bandes de rivière, sinon contribution locale d'une cellule de 1 km².
    float flux = max(climate.g, 0.0) * params.precip_scale;
    float k2 = float(params.factor * params.factor);
    if (own_phase == 0) {
        flux = max(flux, macro_flux_at(m) * k2);
    }
    for (int i = 0; i < upstream_count; i++) {
        if (segment_dist2(cell, macro_center_fine(upstream[i]), own_center) <= half_width2) {
            flux = max(flux, macro_flux_at(upstream[i]) * k2);
        }
    }

    imageStore(out_flow, core, uvec4(water == 0u ? direction : PG_NO_FLOW, 0u, 0u, 0u));
    imageStore(out_flux, core, vec4(water == 0u ? flux : 0.0, 0.0, 0.0, 0.0));
    imageStore(out_water, core, uvec4(water, 0u, 0u, 0u));
}
