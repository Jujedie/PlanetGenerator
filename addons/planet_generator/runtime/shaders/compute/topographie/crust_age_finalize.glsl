#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// CRUST AGE FINALIZATION
// ============================================================================
//
// Ce shader est exécuté APRÈS le JFA pour convertir les distances en âge réel
// et calculer la subsidence thermique.
//
// FORMAT D'ENTRÉE (après JFA):
// - R = seed_x
// - G = seed_y  
// - B = distance² (en pixels²)
// - A = valid flag
//
// FORMAT DE SORTIE:
// - R = distance (km)
// - G = age (Ma)
// - B = subsidence (m)
// - A = valid flag
//
// La subsidence suit le refroidissement de la lithosphère : en sqrt(âge) pour
// la croûte jeune (subsidence_coeff à 100 Ma), puis saturation du modèle de
// plaque (Parsons et Sclater 1977, Stein et Stein 1992) vers 1,15 fois ce
// coefficient pour la croûte ancienne.
//
// Le taux d'expansion est exprimé pour une planète de la taille de la Terre :
// les distances sont ramenées à l'échelle terrestre (× 6371 / rayon), si bien
// que la distribution des âges, donc des profondeurs, ne dépend pas de la
// taille de la planète (lot L9).
//
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// ============================================================================
// BINDINGS
// ============================================================================

// Set 0: Textures
layout(set = 0, binding = 0, rgba32f) uniform readonly  image2D plates_texture;
layout(set = 0, binding = 1, rgba32f) uniform           image2D crust_age_texture;
layout(set = 0, binding = 2, rgba32f) uniform           image2D geo_texture;

// Set 1: Paramètres
layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    float spreading_rate;    // km/Ma (typiquement 20-80)
    float planet_radius;     // km (Terre = 6371)
    float max_age;           // Ma (typiquement 200 Ma max pour croûte océanique)
    float subsidence_coeff;  // Subsidence à 100 Ma, en mètres
    float sea_level;
    float padding2;
} params;

// ============================================================================
// CONSTANTES
// ============================================================================

const float NO_SEED = -1.0;
const float PI = 3.14159265359;
const float EARTH_RADIUS_KM = 6371.0;
// Subsidence maximale (croûte très ancienne) en multiple de subsidence_coeff.
const float PLATE_MODEL_SATURATION = 1.15;

// ============================================================================
// FONCTIONS DE BRUIT POUR RELIEF OCÉANIQUE
// ============================================================================

// Hash simple pour bruit
uint hashOcean(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

float randOcean(uint h) {
    return float(h) / 4294967295.0;
}

// Bruit de valeur 3D évalué sur la sphère unité : continu à la couture
// longitudinale par construction et sans étirement près des pôles.
float oceanNoise3D(vec3 p, uint seed) {
    vec3 shifted = p + vec3(1000.0);
    uvec3 i0 = uvec3(floor(shifted));
    vec3 f = fract(shifted);
    vec3 u = f * f * (3.0 - 2.0 * f);
    float corners[8];
    for (int k = 0; k < 8; k++) {
        uvec3 c = i0 + uvec3(uint(k & 1), uint((k >> 1) & 1), uint((k >> 2) & 1));
        corners[k] = randOcean(hashOcean(c.x + seed) ^ hashOcean(c.y + 7919u) ^ hashOcean(c.z * 31u + 104729u));
    }
    float x00 = mix(corners[0], corners[1], u.x);
    float x10 = mix(corners[2], corners[3], u.x);
    float x01 = mix(corners[4], corners[5], u.x);
    float x11 = mix(corners[6], corners[7], u.x);
    return mix(mix(x00, x10, u.y), mix(x01, x11, u.y), u.z) * 2.0 - 1.0;
}

// fBm bathymétrique sur la sphère. La fréquence de base 15 / (2 pi) conserve
// l'ancienne échelle de 15 cellules de bruit sur la circonférence équatoriale.
float oceanFbmSphere(vec3 unit_point, int octaves, uint seed) {
    vec3 p = pg_noise_rotate(unit_point) * (15.0 / 6.28318530718);
    float value = 0.0;
    float amplitude = 1.0;
    float frequency = 1.0;
    float total = 0.0;

    for (int i = 0; i < octaves; i++) {
        value += amplitude * oceanNoise3D(p * frequency, seed + uint(i) * 1000u);
        total += amplitude;
        amplitude *= 0.5;
        frequency *= 2.0;
    }

    return value / total;
}

// ============================================================================
// MAIN SHADER
// ============================================================================

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);
    float height = geo.r;

    // Les cellules émergées restent explicitement continentales.
    if (height >= params.sea_level) {
        imageStore(crust_age_texture, pixel, vec4(-1.0, -1.0, 0.0, 0.0));
        return;
    }

    float safe_spreading_rate = max(params.spreading_rate, 0.001);
    float safe_max_age = max(params.max_age, 0.0);
    float safe_subsidence_coeff = max(params.subsidence_coeff, 0.0);

    // === DISTANCE À LA DORSALE ET ÂGE ===
    vec4 jfa_data = imageLoad(crust_age_texture, pixel);
    float dist_km;
    float age_ma;
    if (jfa_data.r == NO_SEED || jfa_data.a < 0.5) {
        // Océan sans dorsale atteignable : croûte la plus ancienne.
        dist_km = -1.0;
        age_ma = safe_max_age;
    } else {
        ivec2 seed_cell = ivec2(int(jfa_data.r), int(jfa_data.g));
        dist_km = pg_cell_distance_km(
            pixel, seed_cell, params.width, params.height, params.planet_radius
        );
        // Dorsale symétrique : chaque flanc s'éloigne à spreading_rate / 2.
        float earth_scale = EARTH_RADIUS_KM / max(params.planet_radius, 1.0);
        age_ma = min((2.0 * dist_km * earth_scale) / safe_spreading_rate, safe_max_age);
    }

    // === SUBSIDENCE THERMIQUE (refroidissement puis modèle de plaque) ===
    float subsidence = 0.0;
    if (age_ma > 0.0 && safe_subsidence_coeff > 0.0) {
        float half_space = safe_subsidence_coeff * sqrt(age_ma / 100.0);
        float plateau = PLATE_MODEL_SATURATION * safe_subsidence_coeff;
        subsidence = plateau * tanh(half_space / plateau);
    }

    imageStore(crust_age_texture, pixel, vec4(dist_km, age_ma, subsidence, 1.0));

    // === APPLIQUER LA SUBSIDENCE AU PLANCHER OCÉANIQUE ===
    // base_elevation place la plaine abyssale à la profondeur de dorsale
    // (-2600 m) ; la subsidence l'approfondit selon l'âge. Le plateau et le
    // talus continentaux ne sont pas concernés (poids nul au-dessus de
    // -300 m), les fosses le sont entièrement. Aucune cellule immergée ne
    // remonte au-dessus du niveau de la mer.
    float depth = params.sea_level - height;
    float abyssal = smoothstep(300.0, 2400.0, depth);
    height -= subsidence * abyssal;

    // Collines abyssales et dôme axial des dorsales.
    if (depth > 500.0) {
        vec3 ocean_point = pg_cell_unit_vector(pixel, params.width, params.height);
        height += oceanFbmSphere(ocean_point, 4, 12345u) * 220.0 * abyssal;
        float boundary_signal = imageLoad(plates_texture, pixel).a;
        if (boundary_signal < -0.3) {
            height += 220.0 * clamp((-boundary_signal - 0.3) / 0.7, 0.0, 1.0) * abyssal;
        }
    }
    height = min(height, params.sea_level - 1.0);

    geo.r = height;
    geo.a = params.sea_level - height;
    imageStore(geo_texture, pixel, geo);
}
