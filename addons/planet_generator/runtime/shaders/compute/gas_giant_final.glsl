#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT FINAL MAP — composition finale après advection fluide
// ============================================================================
// Lit le colorant après N itérations d'advection (gas_giant_advect.glsl) et
// applique l'habillage final :
// - netteté des vortex longue durée (leur ovale est recalculé ici à partir
//   de la même liste que les passes précédentes : il reste net quelle que
//   soit la diffusion numérique de l'advection) ;
// - régime polaire : au-delà d'environ 60-65°, brume plus sombre et moins
//   contrastée (aérosols photochimiques des calottes de Jupiter et Saturne) ;
// - légère modulation par la turbulence et compression des hautes lumières.
//
// Entrées :
// - dye_texture (RGBA32F)      : colorant advecté (gas_giant_advect.glsl)
// - velocity_texture (RGBA32F) : R = vx, G = vy, B = turbulence, A = vortex
// - climate_texture (RGBA32F)  : réservée pour compatibilité de binding ;
//                                les géantes ne lancent plus les cartes de
//                                climat terrestre
//
// Sortie :
// - final_map (RGBA8) : Carte finale colorée
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D dye_texture;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D velocity_texture;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D climate_texture;
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D final_map;

layout(set = 1, binding = 0, std140) uniform FinalParams {
    uint seed;
    uint width;
    uint height;
    uint vortex_count;
    float cylinder_radius;
    float avg_temperature;
    float band_count;
    float padding0;
    float polar_lat_n;
    float polar_lat_s;
    float padding1;
    float padding2;
    vec4 zone_color;
    vec4 belt_color;
    vec4 accent_color;
    vec4 haze_color;
} params;

layout(set = 1, binding = 1, std430) readonly buffer JetProfile {
    vec4 profile[];
};

struct Vortex {
    vec4 a;
    vec4 b;
};
layout(set = 1, binding = 2, std430) readonly buffer Vortices {
    Vortex vortices[];
};

const int VORTEX_GREAT_SPOT = 0;
const int VORTEX_WHITE_OVAL = 1;
const int VORTEX_BARGE = 2;
const int VORTEX_POLAR = 3;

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

    return mix(mix(n00, n10, u.y), mix(n01, n11, u.y), u.z);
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

float luminance(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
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
    float abs_lat_deg = abs(degrees(lat));

    vec3 base_color = imageLoad(dye_texture, pos).rgb;
    vec3 zone = params.zone_color.rgb;
    vec3 belt = params.belt_color.rgb;

    // === Turbulence des sommets nuageux ===
    // Moyenne sur les voisins ; éclaircissement léger (convection) sans teinte
    // sombre, qui produisait des taches verticales.
    float vC = imageLoad(velocity_texture, pos).b;
    float vN = imageLoad(velocity_texture, ivec2(pos.x, max(pos.y - 1, 0))).b;
    float vS = imageLoad(velocity_texture, ivec2(pos.x, min(pos.y + 1, h - 1))).b;
    float vE = imageLoad(velocity_texture, ivec2((pos.x + 1) % w, pos.y)).b;
    float vW = imageLoad(velocity_texture, ivec2((pos.x - 1 + w) % w, pos.y)).b;
    float turbulence = (vC + vN + vS + vE + vW) / 5.0;
    base_color *= mix(1.0, 1.03, smoothstep(0.4, 1.0, turbulence));

    // === Vortex longue durée ===
    float companion = 0.0;
    // Le colorant piégé garde sa structure interne (spirale advectée) ; on
    // raffermit seulement la teinte du cœur et un liseré au bord de l'ovale.
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat;
        float dy = lat - vx.a.y;
        float r2 = dx * dx / (vx.a.z * vx.a.z) + dy * dy / (vx.a.w * vx.a.w);
        if (r2 > 12.0) continue;
        float G = exp(-r2);
        float core = smoothstep(0.32, 0.62, G);
        float rim = smoothstep(0.18, 0.30, G) * (1.0 - smoothstep(0.30, 0.42, G));
        int kind = int(vx.b.y + 0.5);
        vec3 target;
        float strength;
        if (kind == VORTEX_GREAT_SPOT) {
            target = params.accent_color.rgb;
            strength = 0.62;
            // Tache sombre (géantes froides, type Grande Tache Sombre de
            // Neptune) : nuages compagnons brillants de méthane sur son bord
            // côté pôle, soulevés par l'écoulement qui la contourne.
            if (luminance(target) < 0.6 * luminance(zone)) {
                float pole_side = sign(vx.a.y);
                float cy = dy - pole_side * 1.15 * vx.a.w;
                float c2 = dx * dx / (1.6 * vx.a.z * 1.6 * vx.a.z) + cy * cy / (0.35 * vx.a.w * 0.35 * vx.a.w);
                companion = max(companion, exp(-c2));
            }
        } else if (kind == VORTEX_WHITE_OVAL) {
            target = mix(zone, vec3(0.95), 0.55);
            strength = 0.45;
        } else if (kind == VORTEX_BARGE) {
            target = mix(belt * 0.70, params.accent_color.rgb * 0.6, 0.35);
            strength = 0.35;
        } else {
            target = vx.b.w > 0.0 ? mix(params.haze_color.rgb, zone, 0.45) : params.haze_color.rgb * 0.82;
            strength = 0.30;
        }
        float lum_ratio = luminance(base_color) / max(luminance(target), 0.02);
        vec3 textured = target * mix(1.0, clamp(lum_ratio, 0.8, 1.2), 0.5);
        base_color = mix(base_color, textured, core * strength);
        // Liseré : légèrement plus sombre que l'environnement (bord du vortex).
        base_color *= 1.0 - 0.06 * rim;
    }

    // === Cirrus de méthane (géantes froides) ===
    // Uranus et Neptune montrent de rares bandes nuageuses très brillantes,
    // fines et étirées d'est en ouest, au-dessus d'une brume uniforme.
    float cold = 1.0 - smoothstep(-175.0, -150.0, params.avg_temperature);
    if (cold > 0.0) {
        float c = cos(lat);
        vec3 q = vec3(c * cos(lon) / 10.0, c * sin(lon) / 10.0, lat) * 26.0;
        float n = fbm(q, 4, 0.55, 2.0, params.seed + 8800u);
        float band_gate = smoothstep(0.55, 0.75, fbm(vec3(lat * 9.0, 3.7, 1.9), 2, 0.5, 2.0, params.seed + 8900u));
        float cirrus = smoothstep(0.60, 0.76, n) * band_gate * cold;
        companion = max(companion, cirrus * 0.85);
    }
    base_color = mix(base_color, vec3(0.93, 0.96, 0.98), companion * 0.75);

    // === Régime polaire ===
    // Brume plus sombre et moins contrastée au-delà de la limite polaire de
    // l'hémisphère : on rapproche la couleur de la brume en conservant une
    // fraction réduite des écarts locaux (petits vortex visibles mais ternes).
    float polar_lat = lat >= 0.0 ? params.polar_lat_n : params.polar_lat_s;
    float polar = smoothstep(polar_lat - 10.0, polar_lat + 6.0, abs_lat_deg);
    vec3 haze = params.haze_color.rgb;
    float local_dev = luminance(base_color) - luminance(mix(belt, zone, 0.5));
    vec3 hazy = haze * (1.0 + 0.35 * local_dev / max(luminance(haze), 0.05));
    base_color = mix(base_color, hazy, polar * 0.70);

    // === Assombrissement vers les pôles (épaisseur optique de la brume) ===
    float polar_darkening = 1.0 - pow(abs(lat) / PG_HALF_PI, 3.0) * 0.20;
    base_color *= polar_darkening;

    // === Compression des hautes lumières ===
    // Préserver des zones claires sans autoriser de grandes surfaces à 1.0.
    float lum = luminance(base_color);
    base_color *= min(1.0, 0.80 / max(lum, 0.001));
    float peak = max(base_color.r, max(base_color.g, base_color.b));
    base_color *= min(1.0, 0.90 / max(peak, 0.001));
    base_color = clamp(base_color, vec3(0.015), vec3(0.90));

    imageStore(final_map, pos, vec4(base_color, 1.0));
}
