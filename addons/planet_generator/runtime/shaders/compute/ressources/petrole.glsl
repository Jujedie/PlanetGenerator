#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/ressources/resource_context.glslinc"

// ============================================================================
// OIL SHADER - Systèmes pétroliers (L12)
// ============================================================================
// Un gisement de pétrole exige une roche mère (bassin sédimentaire, plateau
// ou haut de talus continental, rift ou avant-pays d'une chaîne), une
// biosphère passée (planète Terran ou monde mort), et un piège structural
// (anticlinal, faille) : les champs se concentrent le long des bordures d'un
// réseau cellulaire dont la maille suit la taille de gisement demandée.
// Sortie : RGBA8 noir, alpha = intensité ; transparent ailleurs.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D climate_texture;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D plates_texture;
layout(set = 0, binding = 3, r32f) uniform readonly image2D river_flux_texture;
layout(set = 0, binding = 4, r8ui) uniform readonly uimage2D water_mask_texture;
layout(set = 0, binding = 5, rgba8) uniform writeonly image2D oil_texture;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    uint seed;
    uint planet_type;
    float sea_level;
    float radius_km;         // rayon physique : toutes les échelles sont en km
    float oil_probability;   // 0.001..1, défaut 0.025
    float deposit_size;      // km², défaut 200
    float flux_lo;
    float flux_hi;
    uint padding0;
    uint padding1;
} params;

const uint TYPE_TERRAN = 0u;
const uint TYPE_DEAD = 4u;

uint hash_u(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

float corner(ivec3 c, uint s) {
    uint h = hash_u(uint(c.x) * 0x8da6b343u ^ uint(c.y) * 0xd8163841u ^ uint(c.z) * 0xcb1ab31fu ^ s);
    return float(h) * (1.0 / 4294967295.0);
}

float value_noise(vec3 p, uint s) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    vec3 u = f * f * (3.0 - 2.0 * f);
    ivec3 c = ivec3(i);
    float x00 = mix(corner(c, s), corner(c + ivec3(1, 0, 0), s), u.x);
    float x10 = mix(corner(c + ivec3(0, 1, 0), s), corner(c + ivec3(1, 1, 0), s), u.x);
    float x01 = mix(corner(c + ivec3(0, 0, 1), s), corner(c + ivec3(1, 0, 1), s), u.x);
    float x11 = mix(corner(c + ivec3(0, 1, 1), s), corner(c + ivec3(1, 1, 1), s), u.x);
    return mix(mix(x00, x10, u.y), mix(x01, x11, u.y), u.z);
}

// Distance aux deux points de Voronoï les plus proches (pièges structuraux).
vec2 voronoi(vec3 p, uint s) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    float d1 = 8.0;
    float d2 = 8.0;
    for (int x = -1; x <= 1; x++) {
        for (int y = -1; y <= 1; y++) {
            for (int z = -1; z <= 1; z++) {
                ivec3 c = ivec3(i) + ivec3(x, y, z);
                uint h = hash_u(uint(c.x) * 0x8da6b343u ^ uint(c.y) * 0xd8163841u ^ uint(c.z) * 0xcb1ab31fu ^ s);
                vec3 o = vec3(
                    float(h & 1023u),
                    float((h >> 10) & 1023u),
                    float((h >> 20) & 1023u)
                ) * (1.0 / 1023.0);
                float d = length(vec3(x, y, z) + o - f);
                if (d < d1) { d2 = d1; d1 = d; } else if (d < d2) { d2 = d; }
            }
        }
    }
    return vec2(d1, d2);
}

float height_at(ivec2 cell) {
    return imageLoad(geo_texture, pg_wrap_cell(cell, params.width, params.height)).r;
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }
    // Pas de kérogène sans biosphère passée.
    if (params.planet_type != TYPE_TERRAN && params.planet_type != TYPE_DEAD) {
        imageStore(oil_texture, pixel, vec4(0.0));
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);
    vec4 climate = imageLoad(climate_texture, pixel);
    float boundary = imageLoad(plates_texture, pixel).a;
    float flux = imageLoad(river_flux_texture, pixel).r;
    uint water_type = imageLoad(water_mask_texture, pixel).r;

    float rel = geo.r - params.sea_level;
    bool ocean = rc_is_ocean(water_type);
    float depth = ocean ? max(params.sea_level - geo.r, 0.0) : 0.0;
    float hn = height_at(pixel + ivec2(0, -2));
    float hs = height_at(pixel + ivec2(0, 2));
    float he = height_at(pixel + ivec2(2, 0));
    float hw = height_at(pixel + ivec2(-2, 0));
    // Dénivelé ramené en m/km avec la taille réelle des cellules (grille
    // grossière du pipeline tuilé comprise).
    vec2 cell_km = pg_cell_size_km(pixel, params.width, params.height, params.radius_km);
    float relief = max(
        abs(hn - hs) / (4.0 * cell_km.y),
        abs(he - hw) / (4.0 * cell_km.x)
    );

    float ctx[CTX_COUNT];
    rc_compute_contexts(
        ctx, rel, depth, ocean, relief, 0.0, boundary,
        climate.r, rc_humidity(climate.g), flux,
        params.flux_lo, params.flux_hi, params.planet_type, 1.0
    );

    // Bassins pétroliers : bassins continentaux, plateau, haut du talus
    // (jusqu'à ~1500 m d'eau), rifts et avant-pays des chaînes convergentes.
    float upper_slope = ctx[CTX_TALUS] * (1.0 - smoothstep(1000.0, 1800.0, depth));
    float foreland = ctx[CTX_BASSIN] * smoothstep(0.0, 0.25, boundary);
    float basin = max(max(ctx[CTX_BASSIN], ctx[CTX_PLATEAU]), max(upper_slope * 0.8, ctx[CTX_RIFT] * 0.6));
    basin = max(basin, foreland);
    if (basin < 0.05) {
        imageStore(oil_texture, pixel, vec4(0.0));
        return;
    }

    vec3 p = pg_cell_sphere_point(pixel, params.width, params.height, params.radius_km);
    // Provinces pétrolières (~400 km, moins sur une petite planète) : seule
    // une partie des bassins a une roche mère mûre.
    float coverage = clamp(0.3 * pow(max(params.oil_probability, 1e-4) / 0.025, 0.4), 0.02, 0.9);
    float province_km = clamp(params.radius_km * 0.5, 30.0, 400.0);
    float province = value_noise(p * (1.0 / province_km), params.seed ^ 0x0a11u) * 0.7
        + value_noise(p * (2.35 / province_km), params.seed ^ 0x0a12u) * 0.3;
    province = clamp(0.5 + (province - 0.5) * 2.1, 0.0, 1.0);
    float threshold = 1.0 - coverage;
    float mature = smoothstep(threshold, min(threshold + 0.15, 1.0), province);
    if (mature <= 0.0) {
        imageStore(oil_texture, pixel, vec4(0.0));
        return;
    }

    // Pièges : maille de Voronoï ~ 2 x diamètre d'un champ (deposit_size en km²).
    float field_km = clamp(sqrt(max(params.deposit_size, 1.0)) * 2.0, 2.0, 60.0);
    vec2 v = voronoi(p * (1.0 / field_km), params.seed ^ 0x0a13u);
    float trap = 1.0 - smoothstep(0.08, 0.35, v.y - v.x);
    float intensity = basin * mature * mix(0.25, 1.0, trap);
    intensity *= mix(0.75, 1.0, value_noise(p * (1.0 / 8.0), params.seed ^ 0x0a14u));
    if (intensity < 0.04) {
        imageStore(oil_texture, pixel, vec4(0.0));
        return;
    }
    imageStore(oil_texture, pixel, vec4(0.0, 0.0, 0.0, clamp(intensity, 0.0, 1.0)));
}
