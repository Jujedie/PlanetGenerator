#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"

// ============================================================================
// CLOUD STEP - un pas de la simulation de nuages au runtime (lot L17)
// ============================================================================
// Un pas semi-lagrangien d'ordre 2 (point milieu) sur la sphère :
//   1. vent d'advection = vent de surface L10 x facteur d'altitude, plus les
//      ondes frontales des latitudes moyennes, plus le vent tangentiel des
//      cyclones actifs (fournis par le CPU) ;
//   2. advection de l'eau condensée (nuage), de la vapeur et d'un champ
//      d'étiquettes lagrangiennes qui porte le détail de rendu ;
//   3. thermodynamique locale : relaxation de la vapeur vers la climatologie
//      L10 (évaporation), condensation au-dessus d'un seuil d'humidité qui
//      baisse sous l'ascendance (orographie, convergence, fronts, cyclones) et
//      monte sous la subsidence, évaporation du nuage dans l'air sec,
//      mélange turbulent et précipitations.
//
// Les déplacements sont des rotations de grand cercle : pas de singularité aux
// pôles, raccord exact en longitude. Les longueurs sont celles d'un rayon de
// référence (similitude, comme le transport d'humidité de L10) : un système
// nuageux garde sa taille angulaire quel que soit le rayon de la planète.
//
// env0 : R = vent est (m/s), G = vent nord (m/s), B = eau précipitable (mm),
//        A = ascendance à grande échelle (cm/s)
// env1 : R = température annuelle (°C), G = demi-amplitude saisonnière (°C),
//        B = océan (0/1), A = couverture nuageuse initiale (non utilisée ici)
// état : R = eau nuageuse (mm), G = vapeur (mm), B = pluie (mm/jour),
//        A = ascendance effective (cm/s)
// étiquettes : XYZ = point d'origine (vecteur unité) de la matière de la cellule
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D env0;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D env1;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D state_in;
layout(set = 0, binding = 3, rgba32f) uniform writeonly image2D state_out;
layout(set = 0, binding = 4, rgba32f) uniform readonly image2D label_in;
layout(set = 0, binding = 5, rgba32f) uniform writeonly image2D label_out;
// Deux vec4 par cyclone : (centre xyz, intensité), (rayon rad, vent max m/s,
// hémisphère +1/-1, âge en jours).
layout(set = 0, binding = 6, std430) readonly buffer CycloneBuffer {
    vec4 cyclone_data[];
};

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    uint cyclone_count;
    uint seed;
    float dt_s;
    float season;            // sin(2 pi t / année) : +1 = été boréal
    float ref_radius_m;      // rayon de référence de la similitude
    float wind_mult;         // vent d'altitude / vent de surface
    float humidity_gain;     // kappa : saturation / vapeur climatologique
    float front_strength;    // 0 = pas d'ondes frontales
    float wave_shift_1;      // décalage de longitude de l'onde principale (rad)
    float wave_shift_2;      // décalage de l'onde secondaire (rad)
    float turbulence;        // amplitude de l'ascendance turbulente (cm/s)
    float cyclone_gain;      // facteur du vent tangentiel des cyclones (0 = aucun)
    float cyclone_cloud_gain; // facteur de l'ascendance et de l'apport d'humidité
    float wave_shift_3;      // décalage (rad) des ondes tropicales, qui vont vers l'ouest
} params;

const float CYCLONE_OUTER_FACTOR = 5.5;
const float SPIRAL_ARMS = 2.0;
const float SPIRAL_TWIST = 1.1;
const float CLOUD_RAIN_THRESHOLD_MM = 2.0;

PG_CLOUD_BILINEAR(sample_env0, env0)
PG_CLOUD_BILINEAR(sample_state, state_in)
PG_CLOUD_BILINEAR(sample_label, label_in)

// Déplace `n` à rebours le long du vent (est, nord) en m/s pendant `dt`.
vec3 back_step(vec3 n, vec2 wind, float dt) {
    float speed = length(wind);
    if (speed < 1e-4) {
        return n;
    }
    vec3 east = pg_east_at(n);
    vec3 north = pg_north_at(n);
    vec3 dir = (east * wind.x + north * wind.y) / speed;
    float a = speed * dt / params.ref_radius_m;
    return normalize(n * cos(a) - dir * sin(a));
}

// --- Ondes frontales des latitudes moyennes -----------------------------------
// Deux ondes de Rossby (nombres d'onde 5-6 et 7-8) qui se propagent vers l'est
// le long du rail dépressionnaire. v_pol : vent méridien vers le pôle (m/s) ;
// u_east : sa composante zonale, tirée de la même fonction de courant (le vent
// tourne autour des creux et des crêtes : les fronts s'enroulent en virgule) ;
// uplift : ascendance (cm/s) d'un front sinueux et de son secteur chaud.
void frontal_system(float lat, float lon, out float v_pol, out float u_east, out float uplift) {
    float hemi = lat >= 0.0 ? 1.0 : -1.0;
    float a = abs(lat);
    float centre = radians(47.0);
    float g = exp(-pow((a - centre) / radians(13.0), 2.0));
    // Paquets d'ondes : l'amplitude varie avec la longitude et se propage.
    float packet_phase = pgc_rand(pgc_hash(params.seed ^ 0x7B2F11u)) * PG_TAU;
    g *= 0.45 + 0.55 * (0.5 + 0.5 * sin(2.0 * (lon - 0.5 * params.wave_shift_1) + packet_phase + hemi));
    float m1 = hemi > 0.0 ? 5.0 : 6.0;
    float ph1 = pgc_rand(pgc_hash(params.seed ^ 0x51ED27u)) * PG_TAU;
    float ph2 = pgc_rand(pgc_hash(params.seed ^ 0xA3B1C5u)) * PG_TAU;
    float phase1 = m1 * (lon - params.wave_shift_1) + ph1 + (hemi > 0.0 ? 0.0 : 1.7);
    float phase2 = (m1 + 2.0) * (lon - params.wave_shift_2) + ph2;
    float wave = sin(phase1) + 0.45 * sin(phase2);
    v_pol = params.front_strength * 11.0 * g * wave;
    float wave_int = -cos(phase1) / m1 - 0.45 * cos(phase2) / (m1 + 2.0);
    u_east = params.front_strength * 11.0 * g * wave_int * cos(lat)
        * 2.0 * (a - centre) / (radians(13.0) * radians(13.0));
    float line = centre + radians(6.5) * (sin(phase1 - 0.7) + 0.35 * sin(phase2 - 0.7));
    float band = exp(-pow((a - line) / radians(2.3), 2.0));
    uplift = params.front_strength * g * (0.9 * band + 0.25 * wave);
}

// --- Ondes tropicales -----------------------------------------------------------
// Perturbations d'ascendance qui se propagent vers l'ouest dans la bande
// intertropicale (ondes d'est) : les amas convectifs dérivent au lieu de rester
// figés sur la climatologie de L10. Renvoie une ascendance (cm/s).
float tropical_wave(float lat, float lon) {
    float a = abs(lat);
    float g = exp(-pow((a - radians(8.0)) / radians(9.0), 2.0));
    float ph1 = pgc_rand(pgc_hash(params.seed ^ 0x2C9F4Bu)) * PG_TAU;
    float ph2 = pgc_rand(pgc_hash(params.seed ^ 0x6E1D83u)) * PG_TAU;
    float w1 = sin(9.0 * (lon + params.wave_shift_3) + 5.0 * lat + ph1);
    float w2 = sin(14.0 * (lon + params.wave_shift_3) - 4.0 * lat + ph2);
    return g * (w1 + 0.6 * w2);
}

// --- Cyclones -----------------------------------------------------------------
// Vent tangentiel (Rankine modifié) et convergence de bas niveau, dans le sens
// de la force de Coriolis : antihoraire au nord, horaire au sud (vu d'en haut).
vec3 cyclone_wind_3d(vec3 n) {
    vec3 total = vec3(0.0);
    for (uint i = 0u; i < params.cyclone_count; i++) {
        vec4 a = cyclone_data[2u * i];
        vec4 b = cyclone_data[2u * i + 1u];
        vec3 c = a.xyz;
        float rm = b.x;
        float ang = 2.0 * asin(clamp(length(n - c) * 0.5, 0.0, 1.0));
        float rout = rm * CYCLONE_OUTER_FACTOR;
        if (ang < 1e-5 || ang > 1.6 * rout) {
            continue;
        }
        vec3 toward = c - dot(c, n) * n;
        vec3 outward = -normalize(toward);
        float x = ang / rm;
        float profile = x < 1.0 ? x : pow(x, -0.7);
        float vt = b.y * profile * exp(-pow(ang / (1.15 * rout), 4.0));
        // Le repère (est, nord, zénith) de la grille est direct à l'envers
        // (x -> longitude croissante vers z) : le sens antihoraire vu d'en
        // haut est cross(outward, n), pas cross(n, outward).
        vec3 tangent = b.z * cross(outward, n);
        total += vt * (tangent - 0.30 * outward);
    }
    return total;
}

// Ascendance (cm/s) due aux cyclones : bandes spirales, mur de l'œil et
// subsidence dans l'œil des cyclones intenses ; `boost` = apport d'humidité.
void cyclone_uplift(vec3 n, out float uplift, out float boost) {
    uplift = 0.0;
    boost = 0.0;
    for (uint i = 0u; i < params.cyclone_count; i++) {
        vec4 a = cyclone_data[2u * i];
        vec4 b = cyclone_data[2u * i + 1u];
        vec3 c = a.xyz;
        float intensity = a.w;
        float rm = b.x;
        float ang = 2.0 * asin(clamp(length(n - c) * 0.5, 0.0, 1.0));
        float rout = rm * CYCLONE_OUTER_FACTOR;
        if (ang > 1.6 * rout) {
            continue;
        }
        float x = ang / rm;
        float envelope = exp(-pow(ang / (0.62 * rout), 2.0));
        vec3 ec = pg_east_at(c);
        vec3 nc = pg_north_at(c);
        vec3 v = n - dot(n, c) * c;
        float theta = atan(dot(v, nc), dot(v, ec));
        float psi = SPIRAL_ARMS * (b.z * theta - SPIRAL_TWIST * log(max(x, 0.05)));
        float bands = 0.45 + 0.55 * cos(psi);
        float wall = exp(-pow((x - 1.2) / 0.55, 2.0));
        float eye = smoothstep(0.55, 0.15, x) * smoothstep(0.55, 0.85, intensity);
        uplift += intensity * (5.0 * envelope * bands + 3.0 * wall) - 8.0 * eye;
        boost += intensity * envelope;
    }
}

vec2 wind_at(vec3 n) {
    vec2 pos = pg_unit_vector_to_pos(n, params.width, params.height);
    vec2 wind = sample_env0(pos, params.width, params.height).xy * params.wind_mult;
    float lat = asin(clamp(n.y, -1.0, 1.0));
    float lon = atan(n.z, n.x);
    float v_pol, u_east, up;
    frontal_system(lat, lon, v_pol, u_east, up);
    wind.x += u_east;
    wind.y += (lat >= 0.0 ? 1.0 : -1.0) * v_pol;
    if (params.cyclone_count > 0u) {
        vec3 w3 = cyclone_wind_3d(n) * params.cyclone_gain;
        wind += vec2(dot(w3, pg_east_at(n)), dot(w3, pg_north_at(n)));
    }
    return wind;
}

void main() {
    ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
    uint w = params.width;
    uint h = params.height;
    if (cell.x >= int(w) || cell.y >= int(h)) {
        return;
    }
    float dt = params.dt_s;
    vec3 n = pg_cell_unit_vector(cell, w, h);
    float lat = asin(clamp(n.y, -1.0, 1.0));
    float lon = atan(n.z, n.x);

    // --- Advection (point milieu) -------------------------------------------
    vec2 w0 = wind_at(n);
    vec3 nm = back_step(n, w0, 0.5 * dt);
    vec2 w1 = wind_at(nm);
    vec3 nd = back_step(n, w1, dt);
    vec2 pd = pg_unit_vector_to_pos(nd, w, h);
    vec4 st = sample_state(pd, w, h);
    vec3 label = sample_label(pd, w, h).xyz;
    float label_len = length(label);
    label = label_len > 1e-4 ? label / label_len : n;

    // --- Environnement de la cellule ----------------------------------------
    vec4 e0 = imageLoad(env0, cell);
    vec4 e1 = imageLoad(env1, cell);
    float t_ann = e1.x;
    float amp = e1.y;
    float ocean = e1.z;
    float temp = t_ann + amp * params.season * tanh(4.0 * n.y);
    float w_eq = max(e0.z, 0.3);
    float cc = exp(0.0693 * (temp - t_ann));
    float vs = params.humidity_gain * w_eq * cc;

    // --- Ascendance effective -------------------------------------------------
    float front_v, front_u, front_up;
    frontal_system(lat, lon, front_v, front_u, front_up);
    float cy_up = 0.0;
    float cy_boost = 0.0;
    if (params.cyclone_count > 0u) {
        cyclone_uplift(n, cy_up, cy_boost);
        cy_up *= params.cyclone_cloud_gain;
        cy_boost *= params.cyclone_cloud_gain;
    }
    // Turbulence de moyenne échelle portée par les étiquettes : elle dérive
    // avec le vent et se renouvelle quand les étiquettes se relaxent.
    vec3 tp = pg_noise_rotate(label) * 14.0;
    tp.y += float(params.seed & 255u) * 0.37;
    float turb = pgc_fbm(tp, 3, 0.55, 2.1, params.seed) - 0.5;
    float alat = abs(lat);
    float variability = 0.55 + 0.9 * exp(-pow((alat - radians(48.0)) / radians(16.0), 2.0))
        + 0.6 * exp(-pow(alat / radians(9.0), 2.0));
    float omega = e0.w + front_up + cy_up + 0.7 * params.front_strength * tropical_wave(lat, lon) + params.turbulence * variability * turb * 5.0;

    // --- Humidité et nuage ---------------------------------------------------
    float c = st.x;
    float v = st.y;
    float tau_evap = ocean > 0.5 ? 1.5 * 86400.0 : 4.0 * 86400.0;
    float v_target = w_eq * cc * (1.0 + 0.7 * cy_boost);
    v += (v_target - v) * (1.0 - exp(-dt / tau_evap));

    // Seuil de condensation : plus bas sous l'ascendance, plus haut sous la
    // subsidence (réponse plus douce côté descendant : cumulus de beau temps).
    float lift = omega > 0.0 ? omega / 0.6 : omega / 1.3;
    float rh_c = clamp(0.82 - 0.45 * tanh(lift), 0.25, 1.35);
    float v_crit = vs * rh_c;
    if (v > v_crit) {
        float dc = min((v - v_crit) * (1.0 - exp(-dt / 7200.0)), v);
        v -= dc;
        c += dc;
    } else {
        float de = min(c, (v_crit - v) * (1.0 - exp(-dt / 14400.0)));
        c -= de;
        v += de;
    }
    float mixing = c * (1.0 - exp(-dt / (30.0 * 3600.0)));
    c -= mixing;
    v += mixing;
    float rain = max(c - CLOUD_RAIN_THRESHOLD_MM, 0.0) * (1.0 - exp(-dt / (3.0 * 3600.0)));
    c -= rain;
    float rain_rate = rain / dt * 86400.0;

    // --- Étiquettes : relaxation lente vers la position de la cellule --------
    // Plus rapide dans les cyclones, où le cisaillement étire le détail en fils.
    float label_tau = 24.0 * 3600.0 / (1.0 + 7.0 * min(cy_boost, 1.5));
    label = normalize(mix(label, n, 1.0 - exp(-dt / label_tau)));

    imageStore(state_out, cell, vec4(max(c, 0.0), max(v, 0.0), rain_rate, omega));
    imageStore(label_out, cell, vec4(label, 1.0));
}
