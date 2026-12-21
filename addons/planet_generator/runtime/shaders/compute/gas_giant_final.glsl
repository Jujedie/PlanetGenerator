#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT FINAL MAP — composition finale après advection fluide
// ============================================================================
// Lit le colorant après N itérations d'advection (gas_giant_advect.glsl) et
// applique l'habillage final :
// et lui donne un aspect pixel art (comme le type terrestre : grain fin, aucun
// flou, aucune tache ronde uniforme) :
// - turbulence : le colorant est relu en un point déplacé par un bruit étiré
//   d'est en ouest (gauchissement de domaine), d'autant plus fort que le
//   gradient de ton est élevé : les limites de bandes deviennent dentelées,
//   avec volutes et filaments comme sur les cartes de géantes réelles ;
// - palette indexée : le ton (axe ceinture → zone) est quantifié en niveaux
//   discrets avec tramage de Bayer 4×4 ; la teinte des ceintures varie par
//   bande (brun-orangé, rouge, brun-violet, gris-olive) ;
// - vortex : anneaux concentriques à bords irréguliers (œil sombre, anneaux
//   crème et orangés, collier sombre) au lieu d'un disque uniforme ;
// - régime polaire : au-delà d'environ 60-65°, brume plus sombre et moins
//   contrastée (aérosols photochimiques des calottes de Jupiter et Saturne) ;
// - compression des hautes lumières.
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


// Coordonnées de bruit sans couture, étirées d'est en ouest.
vec3 zonalNoisePoint(float lon, float lat, float stretch) {
    float c = cos(lat);
    return vec3(c * cos(lon) / stretch, c * sin(lon) / stretch, lat);
}

float luminance(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

// ============================================================================
// PIXEL ART : tramage et quantification
// ============================================================================

const float BAYER4[16] = float[16](
    0.0, 8.0, 2.0, 10.0,
    12.0, 4.0, 14.0, 6.0,
    3.0, 11.0, 1.0, 9.0,
    15.0, 7.0, 13.0, 5.0
);

// Seuil de Bayer 4×4 dans [-0.5, 0.5).
float bayer(ivec2 p) {
    return BAYER4[(p.y & 3) * 4 + (p.x & 3)] / 16.0 - 0.46875;
}

// Quantification de x (dans [0,1]) en n niveaux, avec tramage.
float quantize(float x, float n, float dither) {
    return clamp(floor(x * n + 0.5 + dither), 0.0, n) / n;
}

// Plage de ton : s = 0 ceinture, s = 1 zone ; en dehors, filaments plus
// sombres (< 0) ou crêtes crème (> 1).
const float TONE_MIN = -0.38;
const float TONE_MAX = 1.30;
const float TONE_LEVELS = 14.0;

// Rampe de couleur à 3 variantes de teinte (v = 0 brun-orangé, 1 rouge,
// 2 brun-violet/gris-olive). Les tons clairs restent crème dans les 3.
vec3 tone_color(float s, int variant, vec3 zone, vec3 belt, vec3 accent, vec3 haze) {
    float lb = luminance(belt);
    vec3 accent_n = accent * (lb / max(luminance(accent), 0.03));
    vec3 belt_v = belt;
    vec3 zone_v = zone;
    vec3 tilt = vec3(1.0);
    if (variant == 1) {
        belt_v = mix(belt, accent_n, 0.50);
        zone_v = mix(zone, accent_n * 1.35, 0.07);
    } else if (variant == 2) {
        belt_v = mix(belt, mix(haze, vec3(0.44, 0.34, 0.42), 0.5) * (lb / max(luminance(haze), 0.03)), 0.45);
        zone_v = mix(zone, haze, 0.14);
        tilt = vec3(1.06, 0.92, 1.10);
    }
    vec3 dark = belt_v * 0.50 * tilt * vec3(1.02, 0.93, 1.00);
    vec3 mid = mix(belt_v, zone_v, 0.5);
    vec3 cream = mix(zone_v, vec3(0.96, 0.91, 0.76), 0.45);
    if (s < 0.0) return mix(dark, belt_v, smoothstep(TONE_MIN, 0.0, s));
    if (s < 0.5) return mix(belt_v, mid, s * 2.0);
    if (s < 1.0) return mix(mid, zone_v, (s - 0.5) * 2.0);
    return mix(zone_v, cream, smoothstep(1.0, TONE_MAX, s));
}

float ring_table_idx(int i, int n) {
    // Sous-échantillonne la table de 7 anneaux pour les petits vortex.
    return clamp(floor((float(i) + 0.5) / float(n) * 7.0), 0.0, 6.0);
}

// Couleur de l'anneau k (0 = œil, 6 = collier) d'un vortex.
vec3 ring_color(int kind, bool anticyclone, int k, vec3 zone, vec3 belt, vec3 accent, vec3 haze) {
    vec3 cream = mix(zone, vec3(0.97, 0.94, 0.86), 0.50);
    vec3 collar = mix(belt * 0.52, haze * 0.55, 0.35) * vec3(1.00, 0.92, 1.05);
    vec3 acc = accent;
    if (kind == VORTEX_GREAT_SPOT) {
        if (k == 0) return acc * 0.42;
        if (k == 1) return acc * 0.80;
        if (k == 2) return mix(acc, cream, 0.60);
        if (k == 3) return mix(acc, zone, 0.28);
        if (k == 4) return cream;
        if (k == 5) return mix(acc, belt, 0.45);
        return collar;
    } else if (kind == VORTEX_WHITE_OVAL) {
        if (k == 0) return mix(zone, vec3(1.0), 0.55);
        if (k == 1) return cream;
        if (k == 2) return mix(zone, acc, 0.35);
        if (k == 3) return mix(zone, acc, 0.62);
        if (k == 4) return mix(zone, vec3(0.97), 0.32);
        if (k == 5) return mix(belt, zone, 0.35);
        return collar;
    } else if (kind == VORTEX_BARGE) {
        if (k == 0) return belt * 0.50;
        if (k == 1) return belt * 0.62;
        if (k == 2) return mix(belt, acc, 0.40) * 0.80;
        if (k == 3) return belt * 0.80;
        if (k == 4) return mix(belt, zone, 0.45);
        if (k == 5) return mix(belt, zone, 0.20);
        return collar;
    }
    // Petits vortex polaires : cyclones sombres bordés de clair, anticyclones inverses.
    vec3 lo = anticyclone ? zone * 0.95 : haze * 0.60;
    vec3 hi = anticyclone ? mix(zone, vec3(0.96), 0.4) : mix(haze, zone, 0.55);
    if (k == 0 || k == 3) return lo;
    if (k == 1 || k == 4) return hi;
    if (k == 2 || k == 5) return mix(lo, hi, 0.5);
    return haze * 0.62;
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
    float pxs = float(w) / 1024.0;  // échelle en pixels par rapport à 1024×512

    vec3 zone = params.zone_color.rgb;
    vec3 belt = params.belt_color.rgb;
    vec3 accent = params.accent_color.rgb;
    vec3 haze = params.haze_color.rgb;
    float dither = bayer(pos);
    // Géantes froides (Uranus, Neptune) : atmosphère plus calme et lisse.
    float cold = 1.0 - smoothstep(-175.0, -150.0, params.avg_temperature);
    float calm = mix(1.0, 0.35, cold);

    // === Axe de ton ceinture → zone du colorant advecté ===
    vec3 axis = zone - belt;
    float axis_len2 = max(dot(axis, axis), 0.004);

    ivec2 pm = ivec2(pos.x, max(pos.y - max(int(round(2.0 * pxs)), 1), 0));
    ivec2 pp = ivec2(pos.x, min(pos.y + max(int(round(2.0 * pxs)), 1), h - 1));
    float s_n = dot(imageLoad(dye_texture, pm).rgb - belt, axis) / axis_len2;
    float s_s = dot(imageLoad(dye_texture, pp).rgb - belt, axis) / axis_len2;
    // Gradient de ton le long des méridiens : là où une zone touche une
    // ceinture, la turbulence est la plus forte (cisaillement des jets).
    float edge = smoothstep(0.05, 0.55, abs(s_s - s_n));

    // === Gauchissement de domaine (volutes et filaments) ===
    vec3 pw1 = zonalNoisePoint(lon, lat, 6.0) * 7.0;
    vec3 pw2 = zonalNoisePoint(lon, lat, 2.5) * 38.0;
    float wy1 = fbm(pw1 + vec3(11.3, 4.1, 2.9), 3, 0.5, 2.0, params.seed + 3100u) - 0.5;
    float wx1 = fbm(pw1 + vec3(41.7, 8.8, 6.1), 3, 0.5, 2.0, params.seed + 3200u) - 0.5;
    float wy2 = fbm(pw2 + vec3(5.5, 17.2, 3.3), 2, 0.5, 2.0, params.seed + 3300u) - 0.5;
    float wx2 = fbm(pw2 + vec3(23.9, 1.2, 9.4), 2, 0.5, 2.0, params.seed + 3400u) - 0.5;
    float amp = (0.45 + 0.55 * edge) * mix(1.0, 0.55, cold);
    vec2 offset = vec2(
        (wx1 * 50.0 + wx2 * 14.0) * amp,
        (wy1 * 24.0 + wy2 * 9.0) * amp
    ) * pxs;
    ivec2 wp = ivec2(
        (pos.x + int(round(offset.x)) + 4 * w) % w,
        clamp(pos.y + int(round(offset.y)), 0, h - 1)
    );
    vec3 dye = imageLoad(dye_texture, wp).rgb;
    float s = dot(dye - belt, axis) / axis_len2;

    // === Détail fin : crêtes (filaments crème) et stries sombres ===
    vec3 pf = zonalNoisePoint(lon, lat, 7.0) * 70.0;
    float ridge = 1.0 - abs(2.0 * fbm(pf + vec3(2.2, 9.1, 4.4), 3, 0.5, 2.0, params.seed + 3500u) - 1.0);
    float fine = fbm(zonalNoisePoint(lon, lat, 3.0) * 150.0, 2, 0.5, 2.0, params.seed + 3600u) - 0.5;
    // Les crêtes éclaircissent le bord côté zone et assombrissent côté ceinture.
    s += (ridge - 0.55) * 0.95 * calm * edge * (s > 0.5 ? 1.0 : -0.6);
    s += fine * 0.20 * calm * (0.4 + 0.6 * edge);
    // Marbrures de l'intérieur des bandes (nuages en cellules, plages ocre).
    s += (fbm(zonalNoisePoint(lon, lat, 3.5) * 26.0 + vec3(3.3, 8.8, 1.1), 3, 0.5, 2.0, params.seed + 3800u) - 0.5) * 0.45 * calm;
    s = (s - 0.5) * mix(1.12, 0.9, cold) + 0.5;
    s = clamp(s, TONE_MIN, TONE_MAX);

    // === Teinte par bande (variante de la rampe) ===
    float vsel = fbm(zonalNoisePoint(lon, lat, 5.0) * 3.0 + vec3(7.7, 1.3, 5.1), 3, 0.5, 2.0, params.seed + 3700u);
    vsel += (hashFloat(hash3(params.seed + 4244u, uint(abs_lat_deg * 0.45), lat >= 0.0 ? 1u : 2u)) - 0.5) * 0.45;
    int variant = vsel < 0.42 ? 0 : (vsel < 0.62 ? 1 : 2);

    // === Palette indexée : ton quantifié avec tramage ===
    float u = (s - TONE_MIN) / (TONE_MAX - TONE_MIN);
    float uq = quantize(u, TONE_LEVELS, dither * 0.85);
    float sq = TONE_MIN + uq * (TONE_MAX - TONE_MIN);
    vec3 base_color = tone_color(sq, variant, zone, belt, accent, haze);

    // === Vortex : anneaux concentriques à bords irréguliers ===
    float companion = 0.0;
    float lat_px = float(h) / PG_PI;  // pixels par radian de latitude
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat / vx.a.z;
        float dy = (lat - vx.a.y) / vx.a.w;
        float r2 = dx * dx + dy * dy;
        if (r2 > 4.0) continue;
        float r = sqrt(r2);
        float ang = atan(dy, dx);
        int kind = int(vx.b.y + 0.5);
        bool anticyclone = vx.b.w > 0.0;

        // Bords irréguliers et enroulement en spirale (continus en angle).
        vec3 pv = vec3(dx, dy, float(i) * 3.7) * 2.2;
        float jag = fbm(pv + vec3(1.7, 5.3, 0.0), 3, 0.55, 2.0, params.seed + 7100u + i) - 0.5;
        float rw = r + 0.22 * jag + 0.07 * sin(ang - 3.5 * r + float(i));
        float t = rw / 1.7;

        if (kind == VORTEX_GREAT_SPOT || kind == VORTEX_WHITE_OVAL) {
            // Sillage turbulent sombre autour des grands anticyclones.
            float wake_n = fbm(vec3(dx, dy, 0.5) * 2.4 + vec3(float(i)), 2, 0.5, 2.0, params.seed + 7300u);
            float wake = (1.0 - smoothstep(1.7, 2.3, rw)) * step(1.0, t) * step(0.52, wake_n) * (1.0 - cold);
            vec3 wake_col = ring_color(kind, anticyclone, 6, zone, belt, accent, haze);
            base_color = mix(base_color, wake_col, wake * 0.85);
        }
        if (t < 1.0) {
            float semi_px = min(vx.a.z * cos_lat, vx.a.w) * lat_px * 1.7;
            int n = clamp(int(semi_px / 2.2), 2, 7);
            int ring_i = clamp(int(floor(clamp(t, 0.0, 0.9999) * float(n))), 0, n - 1);
            int k = int(ring_table_idx(ring_i, n));
            vec3 rc = ring_color(kind, anticyclone, k, zone, belt, accent, haze);
            // Les géantes froides (Neptune) gardent un vortex discret.
            float contrast = mix(1.0, 0.45, cold);
            base_color = mix(base_color, rc, contrast);
        }
        if (kind == VORTEX_GREAT_SPOT && cold > 0.5 && luminance(accent) < 0.6 * luminance(zone)) {
            // Tache sombre : nuages compagnons brillants de méthane sur son
            // bord côté pôle, soulevés par l'écoulement qui la contourne.
            float pole_side = sign(vx.a.y);
            float cy = (lat - vx.a.y) - pole_side * 1.15 * vx.a.w;
            float cdx = dlon * cos_lat;
            float c2 = cdx * cdx / (2.56 * vx.a.z * vx.a.z) + cy * cy / (0.1225 * vx.a.w * vx.a.w);
            companion = max(companion, step(0.40, exp(-c2) + 0.30 * jag));
        }
    }

    // === Cirrus de méthane (géantes froides) ===
    // Uranus et Neptune montrent de rares bandes nuageuses très brillantes,
    // fines et étirées d'est en ouest, au-dessus d'une brume uniforme.
    if (cold > 0.0) {
        float c = cos(lat);
        vec3 q = vec3(c * cos(lon) / 10.0, c * sin(lon) / 10.0, lat) * 26.0;
        float n = fbm(q, 4, 0.55, 2.0, params.seed + 8800u);
        float band_gate = smoothstep(0.55, 0.75, fbm(vec3(lat * 9.0, 3.7, 1.9), 2, 0.5, 2.0, params.seed + 8900u));
        float cirrus = step(0.64, n) * band_gate * cold;
        companion = max(companion, cirrus);
    }
    base_color = mix(base_color, vec3(0.93, 0.96, 0.98), companion * 0.80);

    // === Régime polaire (niveaux discrets, tramés) ===
    // Brume plus sombre et moins contrastée au-delà de la limite polaire de
    // l'hémisphère : on rapproche la couleur de la brume en conservant une
    // fraction réduite des écarts locaux (petits vortex visibles mais ternes).
    float polar_lat = lat >= 0.0 ? params.polar_lat_n : params.polar_lat_s;
    float polar = smoothstep(polar_lat - 10.0, polar_lat + 6.0, abs_lat_deg);
    float local_dev = luminance(base_color) - luminance(mix(belt, zone, 0.5));
    vec3 hazy = haze * (1.0 + 0.35 * local_dev / max(luminance(haze), 0.05));
    float polar_q = quantize(polar * 0.70, 4.0, dither * 0.7);
    base_color = mix(base_color, hazy, polar_q);

    // === Assombrissement vers les pôles (épaisseur optique de la brume) ===
    float darkening = pow(abs(lat) / PG_HALF_PI, 3.0) * 0.20;
    base_color *= 1.0 - quantize(darkening / 0.20, 4.0, dither * 0.7) * 0.20;

    // === Compression des hautes lumières ===
    // Préserver des zones claires sans autoriser de grandes surfaces à 1.0.
    float lum = luminance(base_color);
    base_color *= min(1.0, 0.80 / max(lum, 0.001));
    float peak = max(base_color.r, max(base_color.g, base_color.b));
    base_color *= min(1.0, 0.90 / max(peak, 0.001));
    base_color = clamp(base_color, vec3(0.015), vec3(0.90));

    imageStore(final_map, pos, vec4(base_color, 1.0));
}
