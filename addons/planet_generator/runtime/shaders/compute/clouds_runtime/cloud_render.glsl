#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/surface_lighting.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"

// ============================================================================
// CLOUD RENDER - état de la simulation vers la texture de nuages (lot L17)
// ============================================================================
// Produit une texture RGBA8 en alpha droit (rgb = couleur, a = opacité, ciel
// clair = 0), même convention que la texture `clouds` de la génération : elle
// se pose directement sur final_map avec PGSurfaceCompositor.
//
// Le nuage lisse de la simulation est durci en bords nets : un bruit de détail
// évalué sur les étiquettes lagrangiennes (donc entraîné avec le vent, jamais
// « figé » dans le repère de la carte) module l'épaisseur avant un seuil étroit.
// Pas de flou rond : le contour du nuage tombe sur un pixel, pas sur un dégradé.
// Le détail peut être rendu à une résolution supérieure à la simulation.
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
    float detail_frequency;  // cycles par radian de la première octave
    float threshold;         // épaisseur (mm) du contour du nuage
    float edge;              // demi-largeur de la transition du contour (mm)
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
    vec4 st = sample_state(pos, params.sim_w, params.sim_h);
    float c = st.x;
    if (c < 0.02) {
        imageStore(cloud_out, pixel, vec4(0.0));
        return;
    }
    vec3 label = sample_label(pos, params.sim_w, params.sim_h).xyz;
    float label_len = length(label);
    label = label_len > 1e-4 ? label / label_len : n;

    // Anisotropie des étiquettes : là où le cisaillement les a étirées (cœur des
    // cyclones, fronts), le bruit de détail se transformerait en fils ; on
    // atténue alors les fines octaves au lieu de montrer des stries.
    vec3 lx = sample_label(pos + vec2(1.0, 0.0), params.sim_w, params.sim_h).xyz;
    vec3 ly = sample_label(pos + vec2(0.0, 1.0), params.sim_w, params.sim_h).xyz;
    vec3 nx = pg_unit_vector_at(pos + vec2(1.0, 0.0), params.sim_w, params.sim_h);
    vec3 ny = pg_unit_vector_at(pos + vec2(0.0, 1.0), params.sim_w, params.sim_h);
    float sx = length(normalize(lx) - label) / max(length(nx - n), 1e-6);
    float sy = length(normalize(ly) - label) / max(length(ny - n), 1e-6);
    float aniso = max(sx, sy) / max(min(sx, sy), 0.25);
    float calm = 1.0 / (1.0 + 0.6 * max(aniso - 1.5, 0.0));

    // Détail : fbm sur la sphère, porté par les étiquettes (il dérive avec le
    // vent). Une grande octave sculpte les bosses du nuage, de fines octaves
    // rongent le contour (chou-fleur) sans jamais le flouter.
    vec3 p = pg_noise_rotate(label) * params.detail_frequency;
    float d = pgc_fbm(p, 4, 0.58, 2.1, params.seed + 7000u);
    float fine = mix(0.5, pgc_fbm(p * 3.2, 2, 0.5, 2.0, params.seed + 9000u), calm);
    float shape = mix(1.0, 0.30 + 1.45 * d, params.detail_gain);
    float c_eff = c * shape + params.detail_gain * 0.28 * (fine - 0.5);

    float body = smoothstep(params.threshold - params.edge, params.threshold + params.edge, c_eff);
    if (body <= 0.0) {
        imageStore(cloud_out, pixel, vec4(0.0));
        return;
    }
    // Épaisseur optique : les voiles minces restent translucides, seuls les
    // cœurs de nuage sont opaques.
    float thick = smoothstep(0.30, 3.0, c_eff);
    float alpha = body * (0.20 + 0.80 * thick);
    alpha *= mix(0.55, 1.0, clamp(params.density, 0.0, 1.0));
    if (alpha < 0.02) {
        imageStore(cloud_out, pixel, vec4(0.0));
        return;
    }

    // Relief éclairé par le soleil conventionnel de la carte (nord-ouest) : le
    // même bruit, décalé d'un pixel vers le soleil, donne la pente éclairée.
    vec2 toward_sun = pg_light_horizontal(PG_SUN_AZIMUTH_DEG);
    vec3 sun3 = pg_east_at(n) * toward_sun.x - pg_north_at(n) * toward_sun.y;
    float d_sun = pgc_fbm(p + pg_noise_rotate(sun3) * 0.12, 4, 0.58, 2.1, params.seed + 7000u);
    float slope = clamp((d - d_sun) * 3.0, -0.35, 0.35);
    float c_sun = sample_state(pos + toward_sun * 1.4, params.sim_w, params.sim_h).x;
    float c_away = sample_state(pos - toward_sun * 1.4, params.sim_w, params.sim_h).x;
    slope += clamp((c_away - c_sun) * 0.25, -0.15, 0.15);

    float optical = smoothstep(0.08, 0.95, alpha);
    vec3 cloud_shadow = vec3(0.66, 0.70, 0.73);
    vec3 cloud_top = vec3(0.97, 0.98, 0.985);
    if (params.atmosphere_type == 1u) {
        cloud_shadow = vec3(0.62, 0.61, 0.48);
        cloud_top = vec3(0.91, 0.86, 0.66);
    } else if (params.atmosphere_type == 2u) {
        cloud_shadow = vec3(0.39, 0.34, 0.32);
        cloud_top = vec3(0.70, 0.66, 0.61);
    } else if (params.atmosphere_type == 4u) {
        cloud_shadow = vec3(0.52, 0.55, 0.53);
        cloud_top = vec3(0.82, 0.83, 0.79);
    } else if (params.atmosphere_type == 5u) {
        cloud_shadow = vec3(0.59, 0.53, 0.47);
        cloud_top = vec3(0.84, 0.79, 0.72);
    }
    float rain_dark = smoothstep(3.0, 40.0, st.z) * 0.30;
    float lum = clamp(optical * 0.62 + d * 0.22 + 0.10 + slope - rain_dark, 0.0, 1.0);
    vec3 rgb = mix(cloud_shadow, cloud_top, lum);
    imageStore(cloud_out, pixel, vec4(rgb, clamp(alpha, 0.0, 1.0)));
}
