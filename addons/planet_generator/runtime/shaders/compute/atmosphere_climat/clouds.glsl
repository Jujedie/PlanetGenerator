#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_look.glslinc"

// ============================================================================
// CLOUDS SHADER - carte de nuages de la génération
// ============================================================================
// Une situation météo plausible, figée : la couverture suit la circulation
// générale (convergence équatoriale, subtropiques dégagés, rails dépressionnaires)
// et des dépressions qui enroulent les fronts en virgule dans le sens de leur
// hémisphère. L'aspect (amas, cirrus, bords) vient de cloud_look.glslinc,
// partagé avec les nuages animés. Tout est évalué sur la sphère : ni couture en
// longitude, ni pincement aux pôles, et les systèmes gardent la même taille
// angulaire quelle que soit la grille de calcul.
//
// Sortie : texture RGBA en alpha droit (A = opacité), avec RGBA = (0,0,0,0) dans
// le ciel clair. Pas de nuages si atmosphere_type == 3 (sans atmosphère).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// Texture de sortie : Nuages (RGBA8) - RGB=couleur, A=opacité
layout(set = 0, binding = 0, rgba8) uniform writeonly image2D clouds_texture;

layout(push_constant, std430) uniform CloudsParams {
    uint seed;
    uint width;
    uint height;
    float cloud_coverage;    // Couverture nuageuse [0, 1] (0.5 = 50%)
    uint atmosphere_type;    // 0=Terre, 1=Toxique, 2=Volcanique, 3=Sans atm
    float cloud_density;     // Densité des nuages [0, 1]
    float pad0;
    float pad1;
} params;

const uint LOWS_PER_HEMISPHERE = 7u;

float hash_unit(uint index, uint salt) {
    return pgc_rand(pgc_hash(params.seed ^ pgc_hash(index * 977u + salt)));
}

vec3 rotate_about(vec3 v, vec3 axis, float angle) {
    float c = cos(angle);
    return v * c + cross(axis, v) * sin(angle) + axis * dot(axis, v) * (1.0 - c);
}

// Dépressions des latitudes moyennes. Renvoie le point d'où vient l'air (`n`
// enroulé autour de chaque centre) et ajoute à `front` le front en virgule.
vec3 wind_up_lows(vec3 n, float wobble, inout float front, inout float dry) {
    vec3 origin = n;
    for (uint i = 0u; i < 2u * LOWS_PER_HEMISPHERE; i++) {
        float hemi = i < LOWS_PER_HEMISPHERE ? 1.0 : -1.0;
        uint k = i % LOWS_PER_HEMISPHERE;
        float lon = (float(k) + 0.75 * hash_unit(i, 11u)) / float(LOWS_PER_HEMISPHERE) * PG_TAU
            + hash_unit(uint(hemi > 0.0), 13u) * PG_TAU;
        float lat = hemi * radians(mix(38.0, 62.0, hash_unit(i, 17u)));
        float radius = mix(0.13, 0.27, hash_unit(i, 19u));
        float strength = mix(0.45, 1.0, hash_unit(i, 23u));
        vec3 centre = vec3(cos(lat) * cos(lon), sin(lat), cos(lat) * sin(lon));
        float d = length(n - centre) / radius;
        if (d > 3.2) {
            continue;
        }
        float inside = exp(-d * d * 0.55);
        // Le repère (est, nord, zénith) de la grille est gaucher : le sens
        // antihoraire vu d'en haut correspond à un angle négatif autour du centre.
        origin = rotate_about(origin, centre, hemi * strength * 2.4 * inside);

        // Front : un bras de spirale qui part du centre et s'étire vers l'équateur.
        vec3 v = n - dot(n, centre) * centre;
        float theta = atan(dot(v, pg_north_at(centre)), dot(v, pg_east_at(centre))) * hemi;
        float arm = theta + 1.45 * log(max(d, 0.06)) + 0.6 + 1.6 * wobble;
        float reach = smoothstep(3.0, 1.1, d);
        front = max(front, strength * reach * smoothstep(0.30, 0.95, cos(arm)));
        // Intrusion d'air sec juste derrière le front.
        dry = max(dry, strength * reach * smoothstep(0.55, 1.0, cos(arm - 1.5)));
    }
    return normalize(origin);
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }
    if (params.atmosphere_type == 3u) {
        imageStore(clouds_texture, pixel, vec4(0.0));
        return;
    }

    vec3 n = pg_cell_unit_vector(pixel, params.width, params.height);
    float f_max = pgc_max_frequency(params.width);
    uint seed = params.seed;
    vec3 q_still = pg_noise_rotate(n);
    vec3 warp = pgc_edge_warp(q_still, f_max, seed);
    // Méandres à grande échelle : aucune bande ne suit un parallèle.
    vec3 meander = pgc_fbm_lod_vec3(q_still, 1.9, 0.5, 3, f_max, seed + 41000u) - 0.5;
    vec3 bent = normalize(n + meander * 0.75 + warp * 0.20);

    float front = 0.0;
    float dry = 0.0;
    vec3 origin = wind_up_lows(normalize(n + warp * 0.07), warp.x + meander.y, front, dry);
    vec3 q = pg_noise_rotate(normalize(origin + meander * 0.25));

    // --- Couverture ----------------------------------------------------------
    float lat = degrees(asin(clamp(bent.y, -1.0, 1.0)));
    float alat = abs(lat);
    float itcz = exp(-pow((lat - 5.0) / 7.5, 2.0));
    float subtropics = exp(-pow((alat - 24.0) / 9.0, 2.0));
    float storm_track = exp(-pow((alat - 52.0) / 14.0, 2.0));
    float polar = smoothstep(68.0, 85.0, alat);
    float circulation = 0.20 * itcz - 0.24 * subtropics + 0.12 * storm_track - 0.12 * polar;

    // Systèmes : grandes zones humides, puis amas de moyenne échelle.
    float synoptic = 0.5 + (pgc_fbm_lod(q, 2.6, 0.55, 4, f_max, seed) - 0.5) * 2.2;
    float cluster = 0.5 + (pgc_fbm_lod(q, 8.0, 0.6, 4, f_max, seed + 10000u) - 0.5) * 2.2;
    float coverage = clamp(params.cloud_coverage, 0.0, 1.0);
    float humid = 0.62 * synoptic + 0.38 * cluster + circulation
        + 0.42 * front - 0.30 * dry + (coverage - 0.5) * 0.85;
    float system_cover = 0.92 * smoothstep(0.42, 0.86, humid);
    float deep = smoothstep(0.62, 1.0, humid);
    float fair_cover = mix(0.10, 0.62, coverage) * smoothstep(0.12, 0.55, humid);
    float cover = 1.0 - (1.0 - system_cover) * (1.0 - 0.7 * fair_cover);

    // --- Aspect --------------------------------------------------------------
    vec3 q_fine = pg_noise_rotate(normalize(mix(n, origin, 0.45)));
    float field = 0.0;
    float depth = 0.0;
    if (cover > PGC_MIN_COVER) {
        field = pgc_mass_field(q, q_fine, f_max, seed).x;
        depth = pgc_mass_depth(field, cover, deep);
    }
    if (0.85 * fair_cover > PGC_MIN_COVER) {
        depth += pgc_mass_depth(pgc_puff_field(q_fine, f_max, seed), 0.85 * fair_cover, 0.4);
    }

    vec3 east = pg_east_at(n);
    vec3 north = pg_north_at(n);
    vec3 flow = normalize(east + north * clamp(meander.x * 5.0, -1.2, 1.2));
    float cirrus_cover = 0.72 * smoothstep(0.34, 0.80, humid + 0.6 * meander.z);
    float cirrus = cirrus_cover > PGC_MIN_COVER && depth < PGC_OPAQUE_DEPTH ? pgc_cirrus_depth(
        pgc_cirrus_field(q_still, pg_noise_rotate(flow), f_max, seed), cirrus_cover) : 0.0;
    if (depth <= 0.0 && cirrus <= 0.0) {
        imageStore(clouds_texture, pixel, vec4(0.0));
        return;
    }
    imageStore(clouds_texture, pixel, pgc_shade_cloud(depth, cirrus,
        clamp((field - 0.5) * 0.16, -0.08, 0.05), 0.0,
        params.cloud_density, params.atmosphere_type));
}
