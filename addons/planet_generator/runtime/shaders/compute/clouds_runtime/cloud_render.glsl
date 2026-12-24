#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/surface_lighting.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_look.glslinc"

// ============================================================================
// CLOUD RENDER - état de la simulation vers la texture de nuages (lot L17)
// ============================================================================
// Produit une texture RGBA8 en alpha droit (rgb = couleur, a = opacité, ciel
// clair = 0), même convention que la texture `clouds` de la génération : elle
// se pose directement sur final_map avec PGSurfaceCompositor.
//
// La simulation donne la couverture ; l'aspect vient de cloud_look.glslinc,
// partagé avec la carte de nuages de la génération. Le bruit de détail est
// évalué sur les étiquettes lagrangiennes : il est entraîné par le vent, jamais
// « figé » dans le repère de la carte. Un rendu plus grand que la simulation
// ajoute du détail.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D state_img;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D label_img;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D cloud_out;

layout(push_constant, std430) uniform Params {
    uint out_w;
    uint out_h;
    uint sim_w;
    uint sim_h;
    uint seed;
    uint atmosphere_type;
    float coverage;          // couverture demandée (0..1)
    float threshold;         // contour du nuage sans détail (mm)
    float edge;              // demi-largeur de ce contour (mm)
    float detail_gain;       // 0 = pas de détail
    float density;           // 0..1
    float pad0;
} params;

PG_CLOUD_BILINEAR(sample_state, state_img)
PG_CLOUD_BILINEAR(sample_label, label_img)

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.out_w) || pixel.y >= int(params.out_h)) {
        return;
    }
    if (params.atmosphere_type == 3u) {
        imageStore(cloud_out, pixel, vec4(0.0));
        return;
    }
    vec3 n = pg_cell_unit_vector(pixel, params.out_w, params.out_h);
    vec2 pos = pg_unit_vector_to_pos(n, params.sim_w, params.sim_h);
    float gain = clamp(params.detail_gain, 0.0, 1.0);
    if (gain <= 0.0) {
        // Sans détail : la seule eau nuageuse simulée, contour net (diagnostic).
        float c = sample_state(pos, params.sim_w, params.sim_h).x;
        float body = smoothstep(params.threshold - params.edge, params.threshold + params.edge, c);
        float depth = body * (0.22 + 2.2 * smoothstep(0.30, 3.0, c));
        imageStore(cloud_out, pixel,
            pgc_shade_cloud(depth, 0.0, 0.0, 0.0, params.density, params.atmosphere_type));
        return;
    }

    vec3 label = sample_label(pos, params.sim_w, params.sim_h).xyz;
    float label_len = length(label);
    label = label_len > 1e-4 ? label / label_len : n;
    float f_max = pgc_max_frequency(params.out_w);
    vec3 q = pg_noise_rotate(label);
    // Le petit détail suit le vent sans être étiré autant que les masses.
    vec3 q_fine = pg_noise_rotate(normalize(mix(n, label, 0.45)));

    // Couverture lue en un point déplacé par le bruit : contours fractals.
    vec3 warp = pgc_edge_warp(q_fine, f_max, params.seed) * 0.16 * gain;
    vec2 warped = pg_unit_vector_to_pos(normalize(n + warp), params.sim_w, params.sim_h);
    vec4 st = sample_state(warped, params.sim_w, params.sim_h);
    float system_cover = 0.92 * (1.0 - exp(-st.x / 1.1));
    float deep = smoothstep(0.8, 2.6, st.x);
    // Cumulus de beau temps et stratocumulus, trop petits pour la grille de la
    // simulation : fréquents dans l'air humide, rares sous une forte subsidence.
    float moist = smoothstep(2.0, 16.0, st.y);
    float fair_cover = mix(0.10, 0.62, params.coverage) * mix(0.25, 1.0, moist)
        * smoothstep(-1.6, 0.6, st.w);
    float cover = 1.0 - (1.0 - system_cover) * (1.0 - 0.7 * fair_cover);

    vec4 field = vec4(0.0);
    float depth = 0.0;
    if (cover > PGC_MIN_COVER) {
        field = pgc_mass_field(q, q_fine, f_max, params.seed);
        depth = pgc_mass_depth(field.x, cover, deep);
    }
    if (0.85 * fair_cover > PGC_MIN_COVER) {
        depth += pgc_mass_depth(pgc_puff_field(q_fine, f_max, params.seed), 0.85 * fair_cover, 0.4);
    }

    // Cirrus : enclume et voile en aval des ascendances, étirés dans le sens du
    // vent. Une étiquette est le lieu d'origine de l'air : son écart à la
    // cellule donne la direction du transport.
    vec3 drift = n - label;
    drift -= dot(drift, n) * n;
    float drift_len = length(drift);
    vec3 flow = drift_len > 1e-3 ? drift / drift_len : pg_east_at(n);
    vec3 upstream = normalize(n - flow * 0.05 + warp * 0.6);
    vec4 st_up = sample_state(pg_unit_vector_to_pos(upstream, params.sim_w, params.sim_h),
        params.sim_w, params.sim_h);
    float cirrus_cover = max(0.78 * (1.0 - exp(-(0.35 * st.x + 0.65 * st_up.x) / 0.8)),
        0.36 * smoothstep(-0.8, 0.8, st_up.w));
    float cirrus = cirrus_cover > PGC_MIN_COVER && depth < PGC_OPAQUE_DEPTH ? pgc_cirrus_depth(
        pgc_cirrus_field(q, pg_noise_rotate(flow), f_max, params.seed), cirrus_cover) : 0.0;
    if (depth <= 0.0 && cirrus <= 0.0) {
        imageStore(cloud_out, pixel, vec4(0.0));
        return;
    }

    // Relief éclairé par le soleil conventionnel de la carte (nord-ouest) : la
    // dérivée du champ vers le soleil donne la pente éclairée.
    vec2 toward_sun = pg_light_horizontal(PG_SUN_AZIMUTH_DEG);
    vec3 sun3 = pg_east_at(n) * toward_sun.x - pg_north_at(n) * toward_sun.y;
    float step_rad = 1.6 * PG_TAU / float(params.out_w);
    float slope = clamp(-dot(field.yzw, pg_noise_rotate(sun3)) * step_rad * 0.65, -0.24, 0.14);
    float rain_dark = smoothstep(3.0, 40.0, st.z) * 0.10;
    imageStore(cloud_out, pixel, pgc_shade_cloud(depth, cirrus, slope, rain_dark,
        params.density, params.atmosphere_type));
}
