#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT DYE INIT — colorant initial (zones et ceintures) avant advection
// ============================================================================
// Peint les zones claires et ceintures sombres calées sur les jets (table
// zonale calculée par gas_giant_phase.gd), ainsi que les vortex longue durée,
// AVANT tout écoulement. Ce colorant est ensuite étiré/tourbillonné par
// gas_giant_advect.glsl le long du champ de gas_giant_velocity_init.glsl.
//
// La palette (zone, ceinture, accent, brume) est choisie côté CPU d'après la
// température moyenne ; la graine ne fait que nuancer chaque bande. Les
// teintes de bande dépendent de l'indice de bande compté depuis l'équateur :
// elles sont donc les mêmes dans les deux hémisphères, à une petite
// variation près.
//
// Sortie :
// - dye_texture (RGBA32F) : RGB = couleur initiale, A = densité (1.0)
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform writeonly image2D dye_texture;

layout(set = 1, binding = 0, std140) uniform DyeParams {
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

const float PROFILE_STEP_DEG = 0.25;
const int PROFILE_SIZE = 721;

const int VORTEX_GREAT_SPOT = 0;
const int VORTEX_WHITE_OVAL = 1;
const int VORTEX_BARGE = 2;
const int VORTEX_POLAR = 3;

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
    float scale = clamp(params.band_count / 12.0, 0.4, 2.2);

    // Bords de bandes légèrement ondulés (avant même l'advection) : décalage
    // de latitude lent, d'environ 15 % de la largeur d'une bande.
    float band_width = radians(65.0) / max(params.band_count, 1.0);
    float wobble = fbm(zonalNoisePoint(lon, lat, 3.0) * 4.0 * scale + vec3(3.1, 7.7, 1.3), 3, 0.5, 2.0, params.seed + 9000u);
    float lat_j = lat + (wobble - 0.5) * 0.30 * band_width;
    vec4 prof = profileAt(lat_j);

    // --- Zones / ceintures ---------------------------------------------------
    float z = clamp(prof.y, -1.2, 1.2);
    vec3 zone = params.zone_color.rgb;
    vec3 belt = params.belt_color.rgb;
    vec3 color = mix(belt, zone, clamp(0.5 + 0.5 * z, 0.0, 1.0));

    // Nuance propre à chaque bande, identique au Nord et au Sud (indice compté
    // depuis l'équateur), plus une petite part propre à l'hémisphère.
    uint band = uint(max(prof.z + 0.5, 0.0));
    uint hemi = lat_j >= 0.0 ? 1u : 2u;
    float shade = hashFloat(hash3(params.seed + 4242u, band, 0u)) - 0.5;
    float shade_h = hashFloat(hash3(params.seed + 4243u, band, hemi)) - 0.5;
    color *= 1.0 + 0.10 * shade + 0.04 * shade_h;
    // Certaines ceintures tirent vers la teinte d'accent (ceintures rousses de
    // Jupiter), la zone équatoriale en reçoit un léger voile.
    bool is_belt = (band % 2u) == 1u;
    float accent_pick = hashFloat(hash3(params.seed + 4244u, band, 0u));
    float accent_mix = is_belt ? (accent_pick < 0.4 ? 0.30 : 0.08) : (band == 0u ? 0.12 : 0.0);
    vec3 accent_tinted = params.accent_color.rgb / max(luminance(params.accent_color.rgb), 0.05) * luminance(color);
    color = mix(color, accent_tinted, accent_mix);

    // Fines stries zonales : c'est ce grain que l'advection étire en filaments.
    float grain = fbm(zonalNoisePoint(lon, lat, 4.0) * 60.0 * scale, 3, 0.5, 2.0, params.seed + 6000u);
    float streak = fbm(zonalNoisePoint(lon, lat, 8.0) * 140.0 * scale, 2, 0.5, 2.0, params.seed + 6100u);
    color += vec3((grain - 0.5) * 0.06 + (streak - 0.5) * 0.04);

    // --- Vortex longue durée -------------------------------------------------
    for (uint i = 0u; i < params.vortex_count; i++) {
        Vortex vx = vortices[i];
        float dlon = mod(lon - vx.a.x + PG_PI, PG_TAU) - PG_PI;
        float dx = dlon * cos_lat;
        float dy = lat - vx.a.y;
        float r2 = dx * dx / (vx.a.z * vx.a.z) + dy * dy / (vx.a.w * vx.a.w);
        if (r2 > 12.0) continue;
        float G = exp(-r2);
        float core = smoothstep(0.30, 0.60, G);
        int kind = int(vx.b.y + 0.5);
        vec3 vortex_color;
        if (kind == VORTEX_GREAT_SPOT) {
            vortex_color = params.accent_color.rgb;
            // Anneau clair autour de la tache (« Red Spot Hollow »).
            float collar = smoothstep(0.08, 0.22, G) * (1.0 - smoothstep(0.22, 0.40, G));
            color = mix(color, mix(zone, vec3(0.95), 0.25), collar * 0.55);
        } else if (kind == VORTEX_WHITE_OVAL) {
            vortex_color = mix(zone, vec3(0.96), 0.55);
        } else if (kind == VORTEX_BARGE) {
            vortex_color = mix(belt * 0.70, params.accent_color.rgb * 0.6, 0.35);
        } else {
            vortex_color = vx.b.w > 0.0 ? mix(params.haze_color.rgb, zone, 0.45) : params.haze_color.rgb * 0.82;
        }
        // Structure interne : spirale légère (la rotation l'enroule ensuite).
        float swirl = fbm(vec3(dx / vx.a.z, dy / vx.a.w, float(i)) * 2.5, 3, 0.5, 2.0, params.seed + 7000u + i);
        vortex_color *= 0.92 + 0.16 * swirl;
        color = mix(color, vortex_color, core);
    }

    imageStore(dye_texture, pos, vec4(clamp(color, 0.02, 0.92), 1.0));
}
