#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT FINAL MAP — composition finale après advection fluide
// ============================================================================
// Lit le colorant après N itérations d'advection (gas_giant_advect.glsl) et
// compose une carte d'aspect « fluide marbré » calquée sur les cartes de
// géantes peintes (référence : Gaseous 01, shinyman) :
// - rouleaux de cisaillement : deux échelles de petits tourbillons sans
//   couleur propre enroulent les coordonnées du bruit, dans le sens du
//   cisaillement des jets (plus forts aux limites de bandes) ;
// - bandes aux limites gauchies par un bruit imbriqué (volutes), marbre doux
//   à l'intérieur avec lignes de niveau et filaments crème ;
// - ammoniac : chaque bande tire une teinte franche de la référence (rouille,
//   tan, olive, aubergine), les ceintures sombres sont des traits étroits et
//   tourmentés, écume crème au bord des zones ;
// - autres températures : rampe de ton par familles (couleurs du profil) ;
// - grands vortex en anneaux concentriques ondulés entourés d'un sillage ;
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
vec3 tone_ramp(float f, vec3 B, vec3 M, vec3 Z, vec3 cream) {
    vec3 shadow = B * vec3(0.62, 0.56, 0.60);
    f = clamp(f, 0.0, 1.0);
    if (f < 0.25) return mix(shadow, B, f / 0.25);
    if (f < 0.50) return mix(B, M, smoothstep(0.25, 0.50, f));
    if (f < 0.75) return mix(M, Z, smoothstep(0.50, 0.75, f));
    return mix(Z, cream, (f - 0.75) / 0.25);
}

// ============================================================================
// MAIN
// ============================================================================

// Tourbillons de cisaillement (rouleaux de Kelvin-Helmholtz) : une grille
// jitterée de petits vortex, sans couleur propre, enroule les coordonnées du
// bruit. Le sens suit le cisaillement local du profil de jets, si bien que
// tous les rouleaux d'une même limite de bandes tournent dans le même sens.
vec2 eddyDisplacement(float lon, float lat, float cell, float amp, uint s) {
    vec2 disp = vec2(0.0);
    int j0 = int(floor(lat / cell));
    for (int dj = -1; dj <= 1; dj++) {
        int j = j0 + dj;
        float lat_row = (float(j) + 0.5) * cell;
        if (abs(lat_row) > PG_HALF_PI) continue;
        int ncx = max(1, int(round(PG_TAU * cos(lat_row) / cell)));
        float cw = PG_TAU / float(ncx);
        int i0 = int(floor(lon / cw));
        for (int di = -1; di <= 1; di++) {
            int i = ((i0 + di) % ncx + ncx) % ncx;
            uint hh = hash3(s, uint(i), uint(j + 4096));
            float h1 = hashFloat(hh);
            float h2 = hashFloat(hash3(hh, 1u, 7u));
            float h3 = hashFloat(hash3(hh, 2u, 9u));
            float lon_c = (float(i) + 0.15 + 0.7 * h1) * cw;
            float lat_c = (float(j) + 0.15 + 0.7 * h2) * cell;
            float cl = max(cos(lat_c), PG_MIN_COS_LAT);
            float dx = (mod(lon - lon_c + PG_PI, PG_TAU) - PG_PI) * cl;
            float dy = lat - lat_c;
            float R = cell * (0.50 + 0.25 * h3);
            float r = length(vec2(dx, dy));
            if (r >= R) continue;
            float e = 1.5 * PROFILE_STEP_DEG * PG_PI / 180.0;
            float du = profileAt(lat_c + e).x - profileAt(lat_c - e).x;
            float zc = profileAt(lat_c).y;
            float wgt = 0.12 + 0.88 * (1.0 - smoothstep(0.25, 0.85, abs(zc)));
            float sgn = du >= 0.0 ? -1.0 : 1.0;
            if (h3 < 0.12) sgn = -sgn;
            float t = 1.0 - r / R;
            float ang = sgn * amp * wgt * (0.6 + 0.8 * h1) * t * t;
            float ca = cos(ang);
            float sa = sin(ang);
            vec2 nd = vec2(ca * dx - sa * dy, sa * dx + ca * dy);
            disp += vec2((nd.x - dx) / cl, nd.y - dy);
        }
    }
    return disp;
}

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
    // Géantes à nuages d'ammoniac : palette calée sur la référence.
    float jup = smoothstep(-145.0, -122.0, params.avg_temperature) * (1.0 - smoothstep(-55.0, -20.0, params.avg_temperature));

    float bc = max(params.band_count, 3.0);
    bool grouped = bc <= 10.0;
    float bw = radians(65.0) / bc;           // demi-période d'une bande
    float fs = clamp(bc / 8.0, 0.6, 2.2);    // fréquence des volutes

    // === Bandes recentrées et écartées autour des vortex ===
    // Un vortex vit au cœur d'une bande (anticyclone dans une zone, cyclone
    // dans une ceinture) : près de lui, la latitude des bandes est décalée
    // pour que le centre de sa bande passe par son centre, puis dilatée pour
    // que les lignes voisines le contournent au lieu de le traverser.
    float lon_n = lon;
    float lat_n = lat;
    float g_max = 0.0;
    float lat_shift = 0.0;
    vec2 twirl = vec2(0.0);
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        int kind = int(vx.b.y + 0.5);
        float sx = kind == VORTEX_WHITE_OVAL ? 1.9 : (kind == VORTEX_BARGE ? 1.9 : 1.05);
        float sy = kind == VORTEX_WHITE_OVAL ? 1.05 : (kind == VORTEX_BARGE ? 1.1 : 1.0);
        float ax = vx.a.z * sx * 1.9;
        float by = vx.a.w * sy * 1.9;
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat / ax;
        float dy = (lat - vx.a.y) / by;
        float r2 = dx * dx + dy * dy;
        if (r2 > 9.0) continue;
        // Centre de la bande du vortex (recherche dans le profil non gauchi).
        float want = vx.b.w > 0.0 ? 1.0 : -1.0;
        float best = vx.a.y;
        float best_z = -2.0;
        for (int k = -10; k <= 10; k++) {
            float la = vx.a.y + float(k) * 0.1 * bw;
            float zk = want * profileAt(la).y - 0.05 * abs(float(k));
            if (zk > best_z) { best_z = zk; best = la; }
        }
        float g = exp(-r2);
        g_max = max(g_max, g);
        float d_lat = lat - vx.a.y;
        lat_shift += g * ((best - vx.a.y) - 0.55 * d_lat);
        // Entraînement de l'écoulement autour du bord : rotation limitée à
        // un anneau extérieur (l'intérieur est recouvert par le vortex), d'où
        // des filaments qui s'enroulent sans bras de spirale.
        float rr = sqrt(r2) * 1.9 / (kind == VORTEX_GREAT_SPOT ? 1.45 : 1.4);
        float ang = -sign(vx.b.x) * 0.85 * smoothstep(0.55, 0.95, rr) * exp(-pow(max(rr - 0.95, 0.0) / 0.6, 2.0));
        float tdx = dx * 1.9;
        float tdy = dy * 1.9;
        float ca = cos(ang);
        float sa = sin(ang);
        twirl.x += (ca * tdx - sa * tdy - tdx) * vx.a.z * sx / cos_lat;
        twirl.y += (sa * tdx + ca * tdy - tdy) * vx.a.w * sy;
    }
    lon_n = lon + twirl.x;
    lat_n = clamp(lat + twirl.y + lat_shift, -PG_HALF_PI, PG_HALF_PI);

    // Rouleaux de cisaillement à deux échelles.
    {
        vec2 d1 = eddyDisplacement(lon_n, lat_n, bw * 1.3, 1.8 * calm, sd + 6100u);
        lon_n += d1.x; lat_n += d1.y;
        vec2 d2 = eddyDisplacement(lon_n, lat_n, bw * 0.55, 2.6 * calm, sd + 6200u);
        lon_n += d2.x; lat_n += d2.y;
    }

    // === Écoulement marbré : gauchissement de domaine imbriqué ===
    // f(p + 4·r), r = fbm(p + 4·q), q = fbm(p) : structure en volutes et
    // filaments typique d'un fluide cisaillé, étirée d'est en ouest.
    vec3 p = zonalNoisePoint(lon_n, lat_n, 1.25) * 2.8 * fs;
    // Gauchissement dans le plan tangent (est + nord) : un gauchissement
    // purement horizontal replie le motif en traits verticaux.
    vec3 east = vec3(-sin(lon_n), cos(lon_n), 0.0);
    vec3 q = vec3(
        fbm(p + vec3(0.0, 0.0, 0.0), 5, 0.5, 2.0, sd + 3100u),
        fbm(p + vec3(5.2, 1.3, 2.8), 5, 0.5, 2.0, sd + 3200u),
        0.0);
    vec3 Wq = east * (q.x - 0.5) * 2.0 + vec3(0.0, 0.0, 0.7 * (q.y - 0.5) * 2.0);
    vec3 r = vec3(
        fbm(p + 2.0 * Wq + vec3(1.7, 9.2, 0.0), 5, 0.5, 2.0, sd + 3300u),
        fbm(p + 2.0 * Wq + vec3(8.3, 2.8, 0.0), 5, 0.5, 2.0, sd + 3400u),
        0.0);
    vec3 Wr = east * (r.x - 0.5) * 2.0 + vec3(0.0, 0.0, 0.7 * (r.y - 0.5) * 2.0);
    float f = fbm(p + 2.0 * Wr, 5, 0.5, 2.0, sd + 3500u);
    // Détail fin, lui aussi gauchi (filaments et petits remous).
    float fine = fbm(zonalNoisePoint(lon_n, lat_n, 0.9) * 11.0 * fs + 1.5 * Wr, 5, 0.55, 2.0, sd + 3600u);
    // Cellules convectives (crêtes) : bouillonnement des limites de bandes.
    float cells = 1.0 - abs(2.0 * fbm(zonalNoisePoint(lon_n, lat_n, 1.1) * 40.0 * fs + 2.0 * Wr + 1.0 * Wq, 4, 0.55, 2.0, sd + 3650u) - 1.0);

    // === Bandes déformées par l'écoulement ===
    vec4 pr0 = profileAt(lat_n);
    float edge0 = 1.0 - smoothstep(0.15, 0.80, abs(pr0.y));
    edge0 *= (!grouped || ((int(pr0.z + 0.5) % 2 == 1) == (pr0.y < 0.0))) ? 1.0 : 0.55;
    float dlat = bw * calm * (
        0.80 * (q.y - 0.5) * 2.0
        + 0.90 * (f - 0.5) * 2.0 * (0.40 + edge0)
        + 0.15 * (fine - 0.5) * 2.0 * edge0 + 0.05 * (cells - 0.5) * 2.0 * edge0
    );
    dlat *= 1.0 - 0.92 * g_max;
    float lat_w = clamp(lat_n + dlat, -PG_HALF_PI, PG_HALF_PI);
    float abs_lat_w_deg = abs(degrees(lat_w));
    vec3 axis = zone - belt;
    float axis_len2 = max(dot(axis, axis), 0.004);
    float s_dye = dot(imageLoad(dye_texture, pos).rgb - belt, axis) / axis_len2;

    float wisp_n = fbm(p * 1.6 + 1.5 * Wr + 0.8 * Wq, 4, 0.5, 2.0, sd + 3700u);
    float wisp = pow(1.0 - abs(2.0 * wisp_n - 1.0), 10.0);
    float sN = (0.85 * f + 0.15 * fine) * 6.0;
    float fr = fract(sN);
    float terr = (floor(sN) + smoothstep(0.80, 1.0, fr)) / 6.0;
    float rim = 1.0 - smoothstep(0.0, 0.12, fr);

    // Les limites de groupes sont des discontinuités : on moyenne quatre
    // sous-échantillons en latitude (anticrénelage des bords de bandes).
    float px_lat = PG_PI / float(h);
    vec3 acc = vec3(0.0);
    vec3 B_c; vec3 M_c; vec3 Z_c; vec3 cream_c; vec3 Bp_c; vec3 Zp_c;
    // Sous-échantillons étalés sur une fraction de bande : les limites de
    // couleur deviennent des dégradés courts, comme un colorant diffusé.
    float spread = max(0.55 * px_lat, 0.075 * bw * calm);
    for (int j = 0; j < 6; j++) {
        float lat_s = clamp(lat_w + (float(j) - 2.5) / 2.5 * spread, -PG_HALF_PI, PG_HALF_PI);
        vec4 pr = profileAt(lat_s);
        float z = clamp(pr.y, -1.0, 1.0);
        float zz = sign(z) * pow(abs(z), 0.6);

        // Ton par groupe de bandes (voir PR 76) : bandes larges et inégales.
        uint k = uint(max(pr.z + 0.5, 0.0));
        uint grp = grouped ? (k + 1u) / 2u : k;
        uint hemi = (lat_s >= 0.0 && hashFloat(hash3(sd + 5100u, grp, 7u)) < 0.20) ? 1u : 0u;
        float tk = hashFloat(hash3(sd + 5000u, grp, hemi));
        // La première ceinture de chaque hémisphère est toujours sombre.
            if (grp == 1u) tk *= 0.5;
            float T = (grp % 2u == 0u) ? mix(0.50, 0.78, tk) : (tk < 0.5 ? mix(0.02, 0.22, tk / 0.5) : mix(0.30, 0.44, (tk - 0.5) / 0.5));
            // Groupe sombre : seule sa moitié ceinture est sombre (bandes
            // sombres étroites comme sur la référence), sa moitié zone
            // reprend un ton moyen rouille.
            if (grouped && grp % 2u == 1u && T < 0.27) T = mix(T, 0.42, smoothstep(-0.25, 0.45, z));
        float F = mix(T + 0.06 * zz, 0.5 + 0.5 * zz, cold);

        F = mix(F, clamp(s_dye, -0.1, 1.1), mix(0.05, 0.25, cold));

        // Plateaux du champ marbré : lignes de niveau nettes (aspect de
        // fluide coloré de la référence) plutôt qu'un dégradé continu.
        float Sm = 0.85 * f + 0.15 * fine;
        F += ((Sm - 0.5) * 0.70 + (terr - Sm) * 0.15 + rim * 0.08) * calm;
        // Filaments clairs enroulés (volutes crème des zones).
        F += wisp * 0.30 * smoothstep(-0.2, 0.3, z) * calm;
        float boundary = (!grouped || ((int(pr.z + 0.5) % 2 == 1) == (z < 0.0))) ? 1.0 : 0.35;
        // Écume crème là où l'écoulement se replie près des limites.
        float edge_w = (1.0 - smoothstep(0.10, 0.75, abs(z))) * boundary;
        F += smoothstep(0.62, 0.80, cells) * 0.34 * edge_w * calm;
        F -= smoothstep(-0.02, -0.12, z) * (1.0 - smoothstep(-0.20, -0.40, z)) * 0.10 * boundary * calm;

        // === Familles de teintes par groupe (symétriques N/S) ===
        float hb = hashFloat(hash3(sd + 5200u, grp, hemi));
        float hz = hashFloat(hash3(sd + 5300u, grp, hemi));
        float lb = luminance(belt);
        if (T < 0.27) hb = 0.45 + 0.55 * hb;
        vec3 B;
        vec3 B_ref;
        if (hb < 0.30) { B = mix(belt, accent, 0.75); B_ref = vec3(0.50, 0.28, 0.20); }                 // rouille
        else if (hb < 0.45) { B = belt * 0.78; B_ref = vec3(0.43, 0.30, 0.24); }                          // brique
        else if (hb < 0.75) { B = with_lum(vec3(0.42, 0.34, 0.40), lb * 0.62); B_ref = vec3(0.35, 0.27, 0.31); } // aubergine
        else { B = with_lum(vec3(0.40, 0.39, 0.32), lb * 0.62); B_ref = vec3(0.31, 0.30, 0.26); }          // olive
        vec3 Z;
        vec3 Z_ref;
        if (hz < 0.22) { Z = zone; Z_ref = vec3(0.76, 0.56, 0.42); }                                      // tan clair
        else if (hz < 0.60) { Z = mix(zone, accent, 0.45); Z_ref = vec3(0.69, 0.47, 0.34); }             // orangé
        else { Z = mix(zone, belt, 0.45); Z_ref = vec3(0.62, 0.40, 0.29); }                              // rouille claire
        B = mix(belt, B, variety);
        Z = mix(zone, Z, variety);
        vec3 M = mix(mix(B, Z, 0.5), mix(mix(belt, accent, 0.5), Z, 0.35), variety);
        vec3 cream = mix(Z, vec3(0.97, 0.93, 0.82), 0.55);
        B = mix(B, B_ref, jup);
        Z = mix(Z, Z_ref, jup);
        M = mix(M, vec3(0.57, 0.37, 0.27), jup);
        cream = mix(cream, vec3(0.88, 0.74, 0.58), jup);
        vec3 col = tone_ramp(F, B, M, Z, cream);
        // Ammoniac : chaque groupe reçoit une teinte franche de la référence
        // (bandes rouille, olive, aubergine, tan), modulée par le marbrage.
        uint ci = hash3(sd + 5600u, grp, hemi) % 4u;
        uint cm = hash3(sd + 5700u, grp, hemi) % 3u;
        vec3 Cj;
        if (grp % 2u == 0u) {
            Cj = ci == 0u ? vec3(0.78, 0.58, 0.43) : (ci == 1u ? vec3(0.68, 0.45, 0.32) : (ci == 2u ? vec3(0.57, 0.32, 0.23) : vec3(0.72, 0.50, 0.36)));
        } else {
            vec3 Cmid = cm == 0u ? vec3(0.53, 0.29, 0.21) : (cm == 1u ? vec3(0.47, 0.29, 0.22) : vec3(0.58, 0.36, 0.26));
            vec3 Cdark = ci == 0u ? vec3(0.34, 0.26, 0.31) : (ci == 1u ? vec3(0.29, 0.29, 0.25) : (ci == 2u ? vec3(0.40, 0.38, 0.32) : vec3(0.31, 0.25, 0.27)));
            // Ceinture sombre : un trait étroit au cœur ; parfois une large
            // bande olive (bas de la référence).
            float core = (hz < 0.25) ? 1.0 : smoothstep(-0.25, -0.60, z + 0.35 * (fine - 0.5) + 0.20 * (cells - 0.5));
            if (hz < 0.25) Cdark = vec3(0.40, 0.39, 0.33);
            Cdark *= 0.88 + 0.55 * (f - 0.5) + 0.20 * (fine - 0.5);
            Cj = mix(Cmid, Cdark, core);
        }
        vec3 col_j = Cj * clamp(1.0 + (F - T) * 1.15, 0.50, 1.50);
        // Écume crème au bord des zones qui jouxtent une ceinture.
        float froth_gate = hashFloat(hash3(sd + 5800u, grp, hemi)) < 0.6 ? 1.0 : 0.35;
        float zone_edge = smoothstep(-0.10, 0.10, z) * (1.0 - smoothstep(0.45, 0.85, z)) * froth_gate;
        float froth = smoothstep(0.55, 0.68, fine + 0.18 * (cells - 0.5) + 0.25 * (1.0 - abs(z) - 0.5)) * zone_edge;
        col_j = mix(col_j, vec3(0.88, 0.75, 0.60), froth * 0.85);
        col_j = mix(col_j, vec3(0.88, 0.74, 0.58), smoothstep(0.85, 1.10, F) * 0.6);
        col = mix(col, col_j * 0.92, jup);


        // === Régime polaire ===
        float polar_lat = lat >= 0.0 ? params.polar_lat_n : params.polar_lat_s;
        float polar = smoothstep(polar_lat - 10.0, polar_lat + 6.0, abs(degrees(lat_s)));
        vec3 Bp = mix(mix(haze * 0.80, B * 0.85, 0.5), with_lum(vec3(0.38, 0.38, 0.30), luminance(haze) * 0.80), 0.6 * variety);
        vec3 Zp = mix(haze, mix(zone, belt, 0.5), 0.45);
        Bp = mix(Bp, vec3(0.30, 0.28, 0.25), jup);
        Zp = mix(Zp, vec3(0.45, 0.36, 0.30), jup);
        float Fp = 0.40 + (F - 0.5) * 0.55 + (f - 0.5) * 0.35 * calm;
        col = mix(col, tone_ramp(Fp, Bp, mix(Bp, Zp, 0.5), Zp, mix(Zp, cream, 0.4)), polar * 0.70);
            acc += col;
            if (j == 2) { B_c = B; M_c = M; Z_c = Z; cream_c = cream; Bp_c = Bp; Zp_c = Zp; }

}
    vec3 base_color = acc / 6.0;
    vec3 B = B_c; vec3 M = M_c; vec3 Z = Z_c; vec3 cream = cream_c; vec3 Bp = Bp_c; vec3 Zp = Zp_c;
    float lb = luminance(belt);

    // === Vortex : anneaux concentriques fondus dans l'écoulement ===
    float companion = 0.0;
    vec3 dark_local = mix(B * 0.80, vec3(0.27, 0.26, 0.23), 0.5 * jup);
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        int kind = int(vx.b.y + 0.5);
        bool anticyclone = vx.b.w > 0.0;
        float reach = kind == VORTEX_GREAT_SPOT ? 1.45 : 1.4;
        float sx = kind == VORTEX_WHITE_OVAL ? 1.9 : (kind == VORTEX_BARGE ? 1.9 : 1.05);
        float sy = kind == VORTEX_WHITE_OVAL ? 1.05 : (kind == VORTEX_BARGE ? 1.1 : 1.0);
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat / (vx.a.z * sx);
        float dy = (lat - vx.a.y) / (vx.a.w * sy);
        float r2 = dx * dx + dy * dy;
        if (r2 > reach * reach * 2.6) continue;
        float ang = atan(dy, dx);
        float hv = hashFloat(hash3(sd + 7700u, i, 3u)) * PG_TAU;
        // Forme irrégulière (lobes lents) et œil décentré.
        float rr = sqrt(r2) * (1.0 + 0.07 * sin(2.0 * ang + hv) + 0.04 * sin(3.0 * ang - 1.7 * hv));
        float outer = smoothstep(0.4, 1.0, rr / reach);
        // Contour net, à peine ondulé (bruit lent seulement : pas de spirale).
        float rw = rr + (0.10 * (q.x - 0.5) + 0.05 * (f - 0.5)) * outer * reach;
        float t = rw / reach;
        // Bord déchiqueté par le marbre (ni ellipse parfaite ni halo flou).
        float vn = fbm(vec3(dx * 2.2, dy * 2.2, float(i) * 7.1), 4, 0.5, 2.0, sd + 7800u);
        float t_edge = t + 0.16 * (vn - 0.5) + 0.06 * (fine - 0.5);
        float contrast = mix(1.0, 0.45, cold);

        float aa = 1.3 * (PG_PI / float(h)) / (vx.a.w * sy * reach);
        if (t < 1.15) {
            float n = kind == VORTEX_GREAT_SPOT ? 4.0 : (kind == VORTEX_WHITE_OVAL ? 5.0 : 3.0);
            float u = clamp(t, 0.0, 1.0);
            vec2 eye_off = 0.12 * vec2(cos(hv), sin(hv));
            float u_e = clamp(length(vec2(dx, dy) / reach - eye_off * (1.0 - u)), 0.0, 1.0);
            float band_pos = u_e * n + 1.5 * (vn - 0.5) + 0.5 * (fine - 0.5) * u;
            // Alternance douce d'anneaux (lignes de niveau d'un tourbillon).
            float ring = 0.5 + 0.5 * cos(band_pos * PG_TAU);
            vec3 c;
            if (kind == VORTEX_GREAT_SPOT) {
                vec3 eye = mix(accent * 0.50, vec3(0.36, 0.14, 0.10), jup);
                vec3 ring_a = mix(mix(accent, cream, 0.45), vec3(0.82, 0.62, 0.50), jup);
                vec3 ring_b = mix(accent * 0.90, vec3(0.62, 0.36, 0.26), jup);
                c = mix(ring_b, ring_a, ring);
                c = mix(c, cream, smoothstep(0.08, 0.0, abs(u - 0.5)) * 0.6);
                c = mix(eye, c, smoothstep(0.12, 0.24, u_e + 0.08 * (fine - 0.5)));
                c = mix(c, dark_local, smoothstep(0.78, 0.92, u));
            } else if (kind == VORTEX_WHITE_OVAL) {
                // Ovale : cœur sombre marbré, liseré clair net au bord.
                vec3 mauve = mix(with_lum(vec3(0.42, 0.34, 0.42), lb * 0.70), vec3(0.38, 0.30, 0.33), jup);
                vec3 pink = mix(mix(mauve, cream, 0.55), vec3(0.66, 0.53, 0.50), jup);
                c = mauve * (0.80 + 0.40 * (f - 0.5) + 0.30 * (fine - 0.5) + 0.15 * smoothstep(0.35, 0.65, u_e));
                float rim_on = smoothstep(0.30, 0.55, fine + 0.3 * (f - 0.5));
                c = mix(c, pink, smoothstep(0.62, 0.74, u_e + 0.10 * (fine - 0.5)) * (1.0 - smoothstep(0.90, 0.97, u)) * rim_on);
                c = mix(c, base_color, 0.18);
                c = mix(c, mix(mauve, pink, 0.4), smoothstep(0.93, 1.0, u));
            } else if (kind == VORTEX_BARGE) {
                c = mix(mix(M, Z, 0.6), M, smoothstep(0.2, 0.55, u) * ring);
                c = mix(c, dark_local, smoothstep(0.60, 0.80, u));
            } else {
                vec3 lo = anticyclone ? mix(Zp, cream, 0.3) : Bp * 0.85;
                vec3 hi = anticyclone ? Zp : mix(Bp, Zp, 0.5);
                c = mix(lo, hi, ring);
            }
            c *= 1.0 + 0.30 * (f - 0.5) * calm;
            float weight = 1.0 - smoothstep(1.0 - aa, 1.0 + aa, t_edge);
            if (kind == VORTEX_POLAR) weight *= 0.6;
            base_color = mix(base_color, c, contrast * weight);
        }
        if (kind == VORTEX_GREAT_SPOT && cold > 0.5 && luminance(accent) < 0.6 * luminance(zone)) {
            // Tache sombre : nuages compagnons brillants de méthane sur son
            // bord côté pôle, soulevés par l'écoulement qui la contourne.
            float pole_side = sign(vx.a.y);
            float cy = (lat - vx.a.y) - pole_side * 1.15 * vx.a.w;
            float cdx = dlon * cos_lat;
            float c2 = cdx * cdx / (2.56 * vx.a.z * vx.a.z) + cy * cy / (0.1225 * vx.a.w * vx.a.w);
            companion = max(companion, smoothstep(0.30, 0.50, exp(-c2) + 0.30 * (fine - 0.5)));
        }
    }

    // === Cirrus de méthane (géantes froides) ===
    if (cold > 0.0) {
        float c = cos(lat);
        vec3 qc = vec3(c * cos(lon) / 10.0, c * sin(lon) / 10.0, lat) * 26.0;
        float n = fbm(qc, 4, 0.55, 2.0, sd + 8800u);
        float band_gate = smoothstep(0.55, 0.75, fbm(vec3(lat * 9.0, 3.7, 1.9), 2, 0.5, 2.0, sd + 8900u));
        float cirrus = smoothstep(0.60, 0.70, n) * band_gate * cold;
        companion = max(companion, cirrus);
    }
    base_color = mix(base_color, vec3(0.93, 0.96, 0.98), companion * 0.80);

    // === Assombrissement vers les pôles (épaisseur optique de la brume) ===
    base_color *= 1.0 - pow(abs(lat) / PG_HALF_PI, 3.0) * 0.20;

    // === Compression des hautes lumières ===
    float lum = luminance(base_color);
    base_color *= min(1.0, 0.82 / max(lum, 0.001));
    float peak = max(base_color.r, max(base_color.g, base_color.b));
    base_color *= min(1.0, 0.92 / max(peak, 0.001));
    base_color = clamp(base_color, vec3(0.015), vec3(0.92));

    imageStore(final_map, pos, vec4(base_color, 1.0));
}
