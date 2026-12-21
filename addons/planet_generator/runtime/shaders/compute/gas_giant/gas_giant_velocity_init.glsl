#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT VELOCITY INIT — champ d'écoulement statique
// ============================================================================
// Calcule un champ de vélocité 2D (vx, vy) à divergence quasi nulle, somme de :
// - jets zonaux u(lat) issus de l'échelle de Rhines (table calculée côté CPU
//   par gas_giant_phase.gd, symétrique à une petite perturbation près) ;
// - vortex longue durée (fonction de courant gaussienne elliptique
//   stationnaire : lignes de courant fermées, le colorant y reste piégé) ;
// - tourbillons multi-échelles dérivés d'une fonction de courant bruitée,
//   étirée d'est en ouest hors des pôles (les jets canalisent les ondes de
//   Rossby), isotrope dans le régime polaire.
//
// Ce champ est calculé UNE SEULE FOIS et sert ensuite à advecter le
// colorant (gas_giant_advect.glsl).
//
// Sortie :
// - velocity_texture (RGBA32F) : R = vx, G = vy (cellules par itération,
//   +y = Sud), B = intensité tourbillonnaire locale, A = marqueur de vortex
//   signé : G_max ∈ [0, 1] du vortex dominant, + anticyclone / - cyclone.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform writeonly image2D velocity_texture;

layout(set = 1, binding = 0, std140) uniform VelocityParams {
    uint seed;
    uint width;
    uint height;
    uint vortex_count;
    float cylinder_radius;  // largeur / 2π : rayon en cellules équatoriales
    float jet_strength;     // vitesse d'une unité de jet (cellules / itération)
    float eddy_strength;    // intensité des tourbillons (cellules / itération)
    float band_count;       // alternances zone/ceinture par hémisphère (Rhines)
    float polar_lat_n;      // début du régime polaire (degrés)
    float polar_lat_s;
    float padding0;
    float padding1;
} params;

// Profil zonal : 721 entrées de -90° à +90° (pas 0,25°).
// x = u (unités de jet), y = Z zone/ceinture, z = indice de bande, w = facteur tourbillons
layout(set = 1, binding = 1, std430) readonly buffer JetProfile {
    vec4 profile[];
};

// Vortex : a = (lon, lat, demi-axe est-ouest, demi-axe nord-sud) en radians,
// b = (vitesse max signée, type, vent de fond au centre, +1 anticyclone/-1 cyclone)
struct Vortex {
    vec4 a;
    vec4 b;
};
layout(set = 1, binding = 2, std430) readonly buffer Vortices {
    Vortex vortices[];
};

const float PROFILE_STEP_DEG = 0.25;
const int PROFILE_SIZE = 721;

// ============================================================================
// BRUIT
// ============================================================================

uint hash(uint x) {
    x ^= x >> 16u;
    x *= 0x45d9f3bu;
    x ^= x >> 16u;
    x *= 0x45d9f3bu;
    x ^= x >> 16u;
    return x;
}

uint hash3(uint x, uint y, uint z) {
    return hash(x ^ (y * 0x27d4eb2du) ^ (z * 0x165667b1u));
}

float hashFloat(uint x) {
    return float(hash(x)) / float(0xFFFFFFFFu);
}

float valueNoise3D(vec3 p, uint s) {
    ivec3 i = ivec3(floor(p));
    vec3 f = fract(p);
    vec3 u = f * f * (3.0 - 2.0 * f);

    float n000 = hashFloat(hash3(uint(i.x) + s, uint(i.y), uint(i.z)));
    float n100 = hashFloat(hash3(uint(i.x + 1) + s, uint(i.y), uint(i.z)));
    float n010 = hashFloat(hash3(uint(i.x) + s, uint(i.y + 1), uint(i.z)));
    float n110 = hashFloat(hash3(uint(i.x + 1) + s, uint(i.y + 1), uint(i.z)));
    float n001 = hashFloat(hash3(uint(i.x) + s, uint(i.y), uint(i.z + 1)));
    float n101 = hashFloat(hash3(uint(i.x + 1) + s, uint(i.y), uint(i.z + 1)));
    float n011 = hashFloat(hash3(uint(i.x) + s, uint(i.y + 1), uint(i.z + 1)));
    float n111 = hashFloat(hash3(uint(i.x + 1) + s, uint(i.y + 1), uint(i.z + 1)));

    float n00 = mix(n000, n100, u.x);
    float n10 = mix(n010, n110, u.x);
    float n01 = mix(n001, n101, u.x);
    float n11 = mix(n011, n111, u.x);

    float n0 = mix(n00, n10, u.y);
    float n1 = mix(n01, n11, u.y);

    return mix(n0, n1, u.z);
}

float fbm(vec3 p, int octaves, float persistence, float lacunarity, uint s) {
    float value = 0.0;
    float amplitude = 1.0;
    float frequency = 1.0;
    float max_value = 0.0;

    for (int i = 0; i < octaves; i++) {
        value += valueNoise3D(p * frequency, s + uint(i) * 7919u) * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
    }

    return value / max_value;
}

// ============================================================================
// PROFIL ZONAL
// ============================================================================

vec4 profileAt(float lat_rad) {
    float f = clamp((degrees(lat_rad) + 90.0) / PROFILE_STEP_DEG, 0.0, float(PROFILE_SIZE - 1));
    int i0 = int(floor(f));
    int i1 = min(i0 + 1, PROFILE_SIZE - 1);
    return mix(profile[i0], profile[i1], f - float(i0));
}

float polarWeight(float lat_rad) {
    float polar_lat = lat_rad >= 0.0 ? params.polar_lat_n : params.polar_lat_s;
    return smoothstep(polar_lat - 8.0, polar_lat + 4.0, abs(degrees(lat_rad)));
}

// ============================================================================
// FONCTION DE COURANT DES TOURBILLONS
// ============================================================================
// Coordonnées de bruit sans couture : la longitude passe par (cos, sin), la
// composante horizontale est comprimée d'un facteur `stretch` (structures
// allongées d'est en ouest), la latitude reste linéaire. Le rayon du cercle
// suit cos(lat) : l'échelle physique est conservée jusqu'aux pôles.
float eddyStream(float lon, float lat, float stretch, float scale) {
    float c = cos(lat);
    vec3 q = vec3(c * cos(lon) / stretch, c * sin(lon) / stretch, lat);
    vec3 offset = vec3(17.3, 41.7, 9.1);
    float psi = 0.0;
    // 3 octaves de fonction de courant, chacune divisée par sa fréquence pour
    // donner des vitesses du même ordre à toutes les échelles.
    float freqs[3] = float[3](3.0, 9.0, 24.0);
    float amps[3] = float[3](1.0, 0.9, 0.75);
    for (int o = 0; o < 3; o++) {
        float f = freqs[o] * scale;
        float n = fbm(q * f + offset * float(o + 1), 3, 0.5, 2.0, params.seed + 1000u * uint(o + 1));
        psi += amps[o] * (n - 0.5) / f;
    }
    return psi;
}

// ============================================================================
// MAIN
// ============================================================================

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    int w = int(params.width);
    int h = int(params.height);
    if (pos.x >= w || pos.y >= h) return;

    float lat = pg_cell_latitude(pos, params.width, params.height);
    float lon = pg_cell_longitude(pos, params.width, params.height);
    float cos_lat = max(cos(lat), PG_MIN_COS_LAT);
    float R = params.cylinder_radius;

    vec4 prof = profileAt(lat);
    float polar = polarWeight(lat);

    // --- Vortex longue durée -------------------------------------------------
    // ψ_i = Γ_i·exp(-(dx²/a² + dy²/b²)) en cellules équatoriales ;
    // u = -∂ψ/∂y, v = ∂ψ/∂x. Γ = V·b / 0.86 pour une vitesse maximale V.
    // Le vent de fond u_c au centre est annulé localement par
    // ψ_c = u_c·dy·W (fenêtre W deux fois plus large, divergence nulle), de
    // sorte que le vortex reste en place pendant toute l'advection.
    float v_east = 0.0;
    float v_north = 0.0;
    float marker = 0.0;
    float marker_abs = 0.0;
    float vortex_cover = 0.0;
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat * R;
        float dy = (lat - vx.a.y) * R;
        float a = vx.a.z * R;
        float b = vx.a.w * R;
        float r2 = dx * dx / (a * a) + dy * dy / (b * b);
        if (r2 > 30.0) continue;
        float G = exp(-r2);
        float gamma = vx.b.x * params.jet_strength * b / 0.86;
        v_east += gamma * G * 2.0 * dy / (b * b);
        v_north += -gamma * G * 2.0 * dx / (a * a);

        float u_c = vx.b.z * params.jet_strength;
        float W = exp(-0.25 * r2);
        v_east += -u_c * W * (1.0 - dy * dy / (2.0 * b * b));
        v_north += -u_c * W * dx * dy / (2.0 * a * a);

        vortex_cover = max(vortex_cover, G);
        if (G > marker_abs) {
            marker_abs = G;
            marker = G * vx.b.w;
        }
    }

    // --- Jets zonaux ---------------------------------------------------------
    v_east += prof.x * params.jet_strength;

    // --- Tourbillons ---------------------------------------------------------
    // Échelle des tourbillons liée à la largeur des bandes (Rhines).
    float scale = clamp(params.band_count / 12.0, 0.4, 2.2);
    float stretch = mix(2.4, 1.0, polar);
    float d_lat = 0.6 / R;
    float d_lon = 0.6 / (R * cos_lat);
    float psi_n = eddyStream(lon, lat + d_lat, stretch, scale);
    float psi_s = eddyStream(lon, lat - d_lat, stretch, scale);
    float psi_e = eddyStream(lon + d_lon, lat, stretch, scale);
    float psi_w = eddyStream(lon - d_lon, lat, stretch, scale);
    // Dérivées par radian d'arc (vitesse sans dimension, O(1)).
    float e_u = -(psi_n - psi_s) / (2.0 * d_lat);
    float e_v = (psi_e - psi_w) / (2.0 * d_lon * cos_lat);
    // Les tourbillons sont plus intenses dans les ceintures et aux pôles et
    // ne pénètrent pas le cœur des vortex.
    float eddy_gain = params.eddy_strength * 0.45 * prof.w * (1.0 - 0.9 * vortex_cover);
    v_east += e_u * eddy_gain;
    v_north += e_v * eddy_gain;

    // Vitesse physique (est, nord) en largeurs de cellule équatoriales, puis
    // convertie en cellules par itération : près des pôles une cellule est
    // plus étroite (plus de colonnes) et plus haute (moins de lignes). Les
    // lignes croissent vers le Sud.
    vec2 cell_size_eq = pg_cell_size_eq(pos, params.width, params.height);
    float vx_cells = v_east / cell_size_eq.x;
    float vy_cells = -v_north / cell_size_eq.y;
    // Garde-fou : à la toute première ligne, une cellule couvre ~10° de
    // longitude ; on borne le déplacement à un quart de tour.
    vx_cells = clamp(vx_cells, -0.25 * float(w), 0.25 * float(w));

    float turbulence = length(vec2(e_u, e_v)) * prof.w;

    imageStore(velocity_texture, pos, vec4(vx_cells, vy_cells, turbulence, marker));
}
