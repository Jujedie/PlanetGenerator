#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT FINAL MAP — composition finale après advection fluide
// ============================================================================
// Lit le colorant après N itérations d'advection (gas_giant_advect.glsl) et
// applique l'habillage final :
// et compose une carte nette au pixel (aucun flou ni texture lissée, comme le
// type terrestre), inspirée des cartes de géantes peintes :
// - bandes larges aux limites turbulentes : la latitude est gauchie par un
//   bruit imbriqué étiré d'est en ouest (volutes), plus fort près des jets ;
// - écume crème en bord de zone (crêtes de bruit), marbrures en cellules à
//   l'intérieur des bandes, paliers de ton doux (lignes de niveau) ;
// - chaque paire zone/ceinture tire sa teinte d'une famille (ceintures
//   rouille, brunes, aubergine ou olive ; zones crème, ocre ou pêche) ;
// - grands vortex en anneaux concentriques ondulés (œil sombre, anneaux crème
//   et orangés, collier sombre) entourés d'un sillage marbré ;
// - le colorant advecté (physique des jets et vortex) reste mêlé au ton ;
// - régime polaire : au-delà d'environ 60-65°, brume plus sombre et moins
//   contrastée (aérosols photochimiques des calottes de Jupiter et Saturne).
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

const float PROFILE_STEP_DEG = 0.25;
const int PROFILE_SIZE = 721;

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

vec4 profileAt(float lat_rad) {
    float f = clamp((degrees(lat_rad) + 90.0) / PROFILE_STEP_DEG, 0.0, float(PROFILE_SIZE - 1));
    int i0 = int(floor(f));
    int i1 = min(i0 + 1, PROFILE_SIZE - 1);
    return mix(profile[i0], profile[i1], f - float(i0));
}

float luminance(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

// Teinte de luminance donnée.
vec3 with_lum(vec3 hue, float lum) {
    return hue * (lum / max(luminance(hue), 0.02));
}

// Rampe de ton : 0 ombre de ceinture, 0.25 ceinture, 0.75 zone, 1 crème.
// Les tons moyens passent par M (orangé chaud) plutôt que par un mélange
// terne ceinture/zone : les ceintures sombres baignent dans un fond ocre.
vec3 tone_ramp(float f, vec3 B, vec3 M, vec3 Z) {
    vec3 shadow = B * vec3(0.56, 0.50, 0.56);
    vec3 cream = mix(Z, vec3(0.97, 0.93, 0.82), 0.55);
    f = clamp(f, 0.0, 1.0);
    if (f < 0.25) return mix(shadow, B, f / 0.25);
    if (f < 0.50) return mix(B, M, smoothstep(0.25, 0.50, f));
    if (f < 0.75) return mix(M, Z, smoothstep(0.50, 0.75, f));
    return mix(Z, cream, (f - 0.75) / 0.25);
}

// Couleur de l'anneau k (0 = œil, 6 = collier) d'un vortex.
vec3 ring_color(int kind, bool anticyclone, int k, vec3 zone, vec3 belt, vec3 accent, vec3 haze) {
    vec3 cream = mix(zone, vec3(0.97, 0.94, 0.86), 0.50);
    vec3 collar = with_lum(mix(vec3(0.40, 0.39, 0.32), haze, 0.3), luminance(belt) * 0.55);
    vec3 acc = accent;
    if (kind == VORTEX_GREAT_SPOT) {
        if (k == 0) return acc * 0.55;
        if (k == 1) return acc * 0.95;
        if (k == 2) return mix(acc, cream, 0.60);
        if (k == 3) return mix(acc, zone, 0.25);
        if (k == 4) return cream;
        if (k == 5) return mix(acc, belt, 0.45);
        return collar;
    } else if (kind == VORTEX_WHITE_OVAL) {
        // Ovale : cœur sombre mauve, halos clairs (référence « Gaseous 01 »).
        vec3 mauve = with_lum(vec3(0.42, 0.34, 0.42), luminance(belt) * 0.70);
        if (k == 0) return mauve * 0.80;
        if (k == 1) return mauve;
        if (k == 2) return mix(mauve, zone, 0.45);
        if (k == 3) return mauve * 1.05;
        if (k == 4) return mix(mauve, cream, 0.60);
        if (k == 5) return mix(haze, zone, 0.50);
        return mix(mauve, belt, 0.5);
    } else if (kind == VORTEX_BARGE) {
        if (k == 0) return belt * 0.45;
        if (k == 1) return mix(belt, acc, 0.40) * 0.70;
        if (k == 2) return belt * 0.62;
        if (k == 3) return mix(belt, acc, 0.50) * 0.85;
        if (k == 4) return mix(belt, zone, 0.40);
        if (k == 5) return belt * 0.70;
        return collar;
    }
    // Petits vortex polaires : cyclones sombres bordés de clair, anticyclones inverses.
    vec3 lo = anticyclone ? mix(haze, zone, 0.55) : haze * 0.62;
    vec3 hi = anticyclone ? mix(zone, vec3(0.96), 0.3) : mix(haze, zone, 0.40);
    if (k == 0 || k == 3) return lo;
    if (k == 1 || k == 4) return hi;
    if (k == 2 || k == 5) return mix(lo, hi, 0.5);
    return haze * 0.66;
}

// Couleur d'anneau continue (transitions nettes d'environ un pixel).
vec3 ring_lookup(float x, int n, float sharp, int kind, bool anticyclone, vec3 zone, vec3 belt, vec3 accent, vec3 haze) {
    x = clamp(x, 0.0, float(n) - 0.001);
    int i = int(floor(x));
    float f = fract(x);
    int k0 = int(clamp(floor((float(i) + 0.5) / float(n) * 7.0), 0.0, 6.0));
    int k1 = int(clamp(floor((float(min(i + 1, n - 1)) + 0.5) / float(n) * 7.0), 0.0, 6.0));
    vec3 c0 = ring_color(kind, anticyclone, k0, zone, belt, accent, haze);
    vec3 c1 = ring_color(kind, anticyclone, k1, zone, belt, accent, haze);
    return mix(c0, c1, smoothstep(1.0 - sharp, 1.0, f));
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

    vec3 zone = params.zone_color.rgb;
    vec3 belt = params.belt_color.rgb;
    vec3 accent = params.accent_color.rgb;
    vec3 haze = params.haze_color.rgb;
    uint sd = params.seed;

    // Géantes froides (Uranus, Neptune) : atmosphère calme, peu de détails.
    float cold = 1.0 - smoothstep(-175.0, -150.0, params.avg_temperature);
    float calm = mix(1.0, 0.30, cold);
    // Variété de teintes par bande : maximale pour les nuages d'ammoniac et
    // d'eau, faible pour les géantes froides, sans nuages ou très chaudes.
    float variety = (1.0 - cold) * (1.0 - smoothstep(60.0, 150.0, params.avg_temperature));

    float bc = max(params.band_count, 3.0);
    bool grouped = bc <= 10.0;
    float bw = radians(65.0) / bc;           // demi-période d'une bande
    float fs = clamp(bc / 8.0, 0.6, 2.2);    // fréquence des volutes

    // === Gauchissement imbriqué de la latitude (volutes, limites dentelées) ===
    vec3 q1 = zonalNoisePoint(lon, lat, 2.0) * 3.0 * fs;
    float a1 = fbm(q1 + vec3(1.7, 9.2, 3.1), 4, 0.5, 2.0, sd + 3100u);
    float b1 = fbm(q1 + vec3(8.3, 2.8, 7.4), 4, 0.5, 2.0, sd + 3200u);
    vec3 q2 = zonalNoisePoint(lon, lat, 1.5) * 7.0 * fs + vec3(a1 - 0.5, b1 - 0.5, 0.0) * 4.0;
    float a2 = fbm(q2 + vec3(4.4, 1.1, 6.6), 4, 0.5, 2.0, sd + 3300u);
    float b2 = fbm(q2 + vec3(2.2, 7.7, 0.9), 4, 0.5, 2.0, sd + 3400u);
    vec3 warp = vec3(a2 - 0.5, b2 - 0.5, a1 - 0.5);

    vec4 pr0 = profileAt(lat);
    float edge0 = 1.0 - smoothstep(0.15, 0.80, abs(pr0.y));
    // Limites entre groupes (bord de ceinture côté pôle) : turbulence maximale.
    edge0 *= (!grouped || ((int(pr0.z + 0.5) % 2 == 1) == (pr0.y < 0.0))) ? 1.0 : 0.55;
    // Turbulence fractale (« chou-fleur ») concentrée sur les limites de bandes.
    vec3 q3 = zonalNoisePoint(lon, lat, 1.0) * 12.0 * fs + warp * 2.0;
    float turb = fbm(q3, 6, 0.62, 2.0, sd + 3500u);
    float billow = abs(2.0 * fbm(q3 * 1.7 + vec3(3.0), 4, 0.6, 2.0, sd + 3550u) - 1.0);
    // Méandres lents de grande amplitude (ondes de Rossby des jets).
    float meander = fbm(zonalNoisePoint(lon, lat, 1.0) * 1.4 * fs + vec3(5.9, 3.3, 8.1), 3, 0.5, 2.0, sd + 3050u) - 0.5;
    float dlat = bw * calm * (
        0.60 * meander * 2.0
        + 0.45 * (a1 - 0.5) * 2.0
        + 0.35 * (a2 - 0.5) * 2.0 * (0.6 + edge0)
        + 1.40 * (turb - 0.5) * 2.0 * (0.25 + edge0)
        + 0.60 * (billow - 0.5) * 2.0 * edge0
    );
    float lat_w = clamp(lat + dlat, -PG_HALF_PI, PG_HALF_PI);
    float abs_lat_w_deg = abs(degrees(lat_w));

    // === Ton : zones/ceintures gauchies + colorant advecté ===
    vec4 pr = profileAt(lat_w);
    float z = clamp(pr.y, -1.0, 1.0);
    float zz = sign(z) * pow(abs(z), 0.6);
    // Rotation lente ou modérée (jusqu'à ~10 alternances par hémisphère) :
    // bandes visibles = groupes de deux bandes physiques (zone + ceinture),
    // chaque groupe a son ton (symétrique N/S), la zone et la ceinture d'un
    // même groupe ne diffèrent que légèrement. Les jets restent les limites,
    // mais on obtient des bandes larges et inégales comme sur la référence.
    // Rotation rapide : bandes physiques directement (nombreuses et fines).
    uint k = uint(max(pr.z + 0.5, 0.0));
    uint grp = grouped ? (k + 1u) / 2u : k;
    uint hemi = (lat_w >= 0.0 && hashFloat(hash3(sd + 5100u, grp, 7u)) < 0.20) ? 1u : 0u;
    float tk = hashFloat(hash3(sd + 5000u, grp, hemi));
    float T = (grp % 2u == 0u) ? mix(0.50, 0.85, tk) : (tk < 0.65 ? mix(0.02, 0.26, tk / 0.65) : mix(0.30, 0.44, (tk - 0.65) / 0.35));
    // Géantes froides : bandes physiques directement (contraste faible).
    float F = mix(T + 0.06 * zz, 0.5 + 0.5 * zz, cold);

    vec3 axis = zone - belt;
    float axis_len2 = max(dot(axis, axis), 0.004);
    ivec2 dp = ivec2(
        (pos.x + int(round(warp.x * 24.0 * float(w) / 1024.0)) + 4 * w) % w,
        clamp(pos.y + int(round(dlat / PG_PI * float(h))), 0, h - 1)
    );
    float s_dye = dot(imageLoad(dye_texture, dp).rgb - belt, axis) / axis_len2;
    F = mix(F, clamp(s_dye, -0.1, 1.1), mix(0.08, 0.25, cold));

    // Marbrures en cellules à l'intérieur des bandes.
    vec3 qm = zonalNoisePoint(lon, lat_w, 1.4) * 9.0 * fs + warp * 1.5;
    float mot = fbm(qm, 4, 0.5, 2.0, sd + 3600u) - 0.5;
    F += mot * 0.42 * calm;
    // Écume crème : crêtes fines au bord des zones.
    float edge_w = (1.0 - smoothstep(0.10, 0.70, abs(z))) * ((!grouped || ((int(pr.z + 0.5) % 2 == 1) == (z < 0.0))) ? 1.0 : 0.35);
    vec3 qr = zonalNoisePoint(lon, lat_w, 1.3) * 20.0 * fs + warp * 3.0;
    float ridge = 1.0 - abs(2.0 * fbm(qr, 5, 0.55, 2.0, sd + 3700u) - 1.0);
    F += pow(ridge, 4.0) * 0.34 * edge_w * calm;
    // Grain au pixel (net, jamais lissé).
    vec3 qg = zonalNoisePoint(lon, lat, 1.0) * float(h) * 0.45;
    F += (fbm(qg, 2, 0.5, 2.0, sd + 3800u) - 0.5) * 0.07;
    // Paliers doux (lignes de niveau des cartes peintes).
    float fl = F * 7.0;
    F = mix(F, (floor(fl) + smoothstep(0.30, 0.70, fract(fl))) / 7.0, 0.70);

    // === Familles de teintes par paire zone/ceinture (symétriques N/S) ===
    float hb = hashFloat(hash3(sd + 5200u, grp, hemi));
    float hz = hashFloat(hash3(sd + 5300u, grp, hemi));
    float lb = luminance(belt);
    vec3 B;
    // Les groupes les plus sombres prennent les teintes aubergine ou olive.
    if (T < 0.27) hb = 0.45 + 0.55 * hb;
    if (hb < 0.30) B = mix(belt, accent, 0.75);                                     // rouille
    else if (hb < 0.45) B = belt * 0.78;                                            // brun
    else if (hb < 0.75) B = with_lum(vec3(0.42, 0.34, 0.40), lb * 0.62);            // aubergine
    else B = with_lum(vec3(0.40, 0.39, 0.32), lb * 0.62);                           // olive
    vec3 Z;
    if (hz < 0.22) Z = zone;                                                        // crème
    else if (hz < 0.60) Z = mix(zone, accent, 0.45);                                // pêche orangé
    else Z = mix(zone, belt, 0.45);                                                 // ocre
    B = mix(belt, B, variety);
    Z = mix(zone, Z, variety);
    vec3 M = mix(mix(B, Z, 0.5), mix(mix(belt, accent, 0.5), Z, 0.35), variety);
    vec3 base_color = tone_ramp(F, B, M, Z);

    // === Régime polaire ===
    float polar_lat = lat >= 0.0 ? params.polar_lat_n : params.polar_lat_s;
    float polar = smoothstep(polar_lat - 10.0, polar_lat + 6.0, abs_lat_w_deg);
    vec3 Bp = mix(mix(haze * 0.80, B * 0.85, 0.5), with_lum(vec3(0.38, 0.38, 0.30), luminance(haze) * 0.80), 0.6 * variety);
    vec3 Zp = mix(haze, mix(zone, belt, 0.5), 0.45);
    float Fp = 0.40 + (F - 0.5) * 0.55 + mot * 0.45 * calm;
    base_color = mix(base_color, tone_ramp(Fp, Bp, mix(Bp, Zp, 0.5), Zp), polar * 0.70);

    // === Petits tourbillons (« rondelles ») semés dans les bandes ===
    // Grille jitterée sur la sphère (cellules d'environ 5° × 5°) : quelques
    // cellules porte un petit vortex à 2-3 anneaux, plus fréquents
    // dans les ceintures sombres et près des pôles.
    {
        float cell = radians(5.0);
        vec2 g = vec2(lon * cos_lat, lat) / cell;
        ivec2 gi = ivec2(floor(g));
        float best = 1e9;
        vec2 best_d = vec2(0.0);
        float best_r = 0.0;
        uint best_h = 0u;
        for (int oy = -1; oy <= 1; oy++) {
            for (int ox = -1; ox <= 1; ox++) {
                ivec2 c = gi + ivec2(ox, oy);
                uint hc = hash3(sd + 9100u, uint(c.x + 100000), uint(c.y + 100000));
                float chance = (F < 0.40 ? 0.06 : 0.015) + 0.08 * polar;
                if (hashFloat(hc) > chance * calm) continue;
                vec2 center = vec2(c) + vec2(hashFloat(hc ^ 0x9e3779b9u), hashFloat(hc ^ 0x7f4a7c15u));
                vec2 d = g - center;
                d.x *= 0.75;
                float rad = mix(0.26, 0.46, hashFloat(hc ^ 0x2545f491u));
                float rr = length(d) / rad;
                if (rr < best) { best = rr; best_d = d; best_r = rad; best_h = hc; }
            }
        }
        if (best < 1.0) {
            float rj = best + 0.05 * sin(atan(best_d.y, best_d.x) * 2.0 + float(best_h & 15u)) + 0.10 * mot;
            float rim = smoothstep(0.55, 0.66, rj) * (1.0 - smoothstep(0.86, 0.98, rj));
            float core = 1.0 - smoothstep(0.28, 0.38, rj);
            bool light_core = (best_h & 1u) == 0u;
            vec3 dark = base_color * vec3(0.70, 0.64, 0.70);
            vec3 light = mix(base_color, vec3(0.95, 0.90, 0.80), 0.35);
            base_color = mix(base_color, dark, rim * 0.85);
            base_color = mix(base_color, light_core ? light : dark, core * 0.75);
        }
    }

    // === Vortex : anneaux concentriques ondulés et sillage marbré ===
    float companion = 0.0;
    float lat_px = float(h) / PG_PI;  // pixels par radian de latitude
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        int kind = int(vx.b.y + 0.5);
        bool anticyclone = vx.b.w > 0.0;
        float reach = (kind == VORTEX_GREAT_SPOT || kind == VORTEX_WHITE_OVAL) ? 1.9 : 1.6;
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat / vx.a.z;
        float dy = (lat - vx.a.y) / vx.a.w;
        float r2 = dx * dx + dy * dy;
        if (r2 > reach * reach * 2.4) continue;
        float r = sqrt(r2);
        float ang = atan(dy, dx);

        vec3 pv = vec3(dx, dy, float(i) * 3.7) * 2.0;
        float jag = fbm(pv + vec3(1.7, 5.3, 0.0), 4, 0.55, 2.0, sd + 7100u + i) - 0.5;
        float rw = r + 0.30 * jag + 0.08 * mot + 0.06 * sin(ang - 3.0 * r + float(i));
        float t = rw / reach;

        // Sillage : marbrures sombres autour des grands vortex.
        if (t > 0.95 && (kind == VORTEX_GREAT_SPOT || kind == VORTEX_WHITE_OVAL)) {
            float wake_n = fbm(vec3(dx, dy, float(i)) * 3.0, 4, 0.55, 2.0, sd + 7300u);
            float wake = (1.0 - smoothstep(1.0, 1.5, t)) * smoothstep(0.45, 0.60, wake_n) * (1.0 - cold);
            vec3 wake_col = ring_color(kind, anticyclone, 6, zone, belt, accent, haze);
            base_color = mix(base_color, wake_col, wake * 0.75);
        }
        if (t < 1.0) {
            float semi_px = min(vx.a.z * cos_lat, vx.a.w) * lat_px * reach;
            int n = clamp(int(semi_px / 3.0), kind == VORTEX_BARGE ? 3 : 2, 7);
            float sharp = clamp(1.6 * float(n) / max(semi_px, 1.0), 0.05, 0.5);
            vec3 rc = ring_lookup(t * float(n), n, sharp, kind, anticyclone, zone, belt, accent, haze);
            rc *= 1.0 + 0.18 * mot * calm;
            float contrast = mix(1.0, 0.45, cold);
            // Bord extérieur fondu sur ~1 px dans le sillage.
            float edge_fade = 1.0 - smoothstep(1.0 - 1.0 / max(semi_px, 1.0), 1.0, t);
            base_color = mix(base_color, rc, contrast * edge_fade);
        }
        if (kind == VORTEX_GREAT_SPOT && cold > 0.5 && luminance(accent) < 0.6 * luminance(zone)) {
            // Tache sombre : nuages compagnons brillants de méthane sur son
            // bord côté pôle, soulevés par l'écoulement qui la contourne.
            float pole_side = sign(vx.a.y);
            float cy = (lat - vx.a.y) - pole_side * 1.15 * vx.a.w;
            float cdx = dlon * cos_lat;
            float c2 = cdx * cdx / (2.56 * vx.a.z * vx.a.z) + cy * cy / (0.1225 * vx.a.w * vx.a.w);
            companion = max(companion, smoothstep(0.35, 0.45, exp(-c2) + 0.30 * jag));
        }
    }

    // === Cirrus de méthane (géantes froides) ===
    // Uranus et Neptune montrent de rares bandes nuageuses très brillantes,
    // fines et étirées d'est en ouest, au-dessus d'une brume uniforme.
    if (cold > 0.0) {
        float c = cos(lat);
        vec3 q = vec3(c * cos(lon) / 10.0, c * sin(lon) / 10.0, lat) * 26.0;
        float n = fbm(q, 4, 0.55, 2.0, sd + 8800u);
        float band_gate = smoothstep(0.55, 0.75, fbm(vec3(lat * 9.0, 3.7, 1.9), 2, 0.5, 2.0, sd + 8900u));
        float cirrus = smoothstep(0.62, 0.68, n) * band_gate * cold;
        companion = max(companion, cirrus);
    }
    base_color = mix(base_color, vec3(0.93, 0.96, 0.98), companion * 0.80);

    // === Assombrissement vers les pôles (épaisseur optique de la brume) ===
    base_color *= 1.0 - pow(abs(lat) / PG_HALF_PI, 3.0) * 0.20;

    // === Compression des hautes lumières ===
    // Préserver des zones claires sans autoriser de grandes surfaces à 1.0.
    float lum = luminance(base_color);
    base_color *= min(1.0, 0.82 / max(lum, 0.001));
    float peak = max(base_color.r, max(base_color.g, base_color.b));
    base_color *= min(1.0, 0.92 / max(peak, 0.001));
    base_color = clamp(base_color, vec3(0.015), vec3(0.92));

    imageStore(final_map, pos, vec4(base_color, 1.0));
}
