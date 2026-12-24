#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/dry_geology.glslinc"

// ============================================================================
// RELIEF DES MONDES SANS VIE (types 3 et 5)
// ============================================================================
// La Lune, Mercure et Mars n'ont pas de tectonique des plaques : pas de
// chaînes de montagnes en réseau ni de croûte océanique. Leur relief vient des
// impacts géants, du volcanisme et, sur Mars, d'un contraste entre deux
// hémisphères et de grands fossés. Ce shader remplace le relief tectonique de
// base_elevation.glsl ; cratering.glsl y ajoute ensuite les cratères.
//
// L'altitude 0 est la surface moyenne, comme les références d'altitude lunaire
// et martienne : sans mer, le point le plus bas n'a rien de particulier.
//
// Les formes (bassins, volcans, fossés) sont tirées sur le CPU, en kilomètres.
// geo.B reçoit les provinces géologiques (dry_geology.glslinc).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform image2D geo_texture;

layout(push_constant, std430) uniform Params {
    uint seed;
    uint width;
    uint height;
    uint feature_count;
    vec4 lowland_axis;       // xyz : centre des basses terres, w : contraste (m), 0 = aucun
    vec4 rise;               // xyz : centre du bombement volcanique, w : hauteur (m)
    float radius_km;
    float roughness;         // amplitude relative du relief local
    float datum_m;           // retranché pour que la moyenne soit voisine de 0
    float maria_level_m;     // cote de la lave sur la face mince (type 3)
    vec4 thin_side;          // xyz : centre de la face à croûte mince, w : 1 = présente
} params;

const float KIND_BASIN = 0.0;
const float KIND_SHIELD = 1.0;
const float KIND_CANYON = 2.0;

struct Feature {
    vec4 a;   // xyz : centre (ou début du fossé), w : rayon ou demi-largeur (km)
    vec4 b;   // xyz : fin du fossé, w : profondeur ou hauteur (m)
    vec4 c;   // x : type, y : remplissage de lave 0-1, z : phase, w : libre
};

layout(set = 1, binding = 0, std430) readonly buffer Features {
    Feature features[];
};

vec3 gradient_at(ivec3 cell, uint noise_seed) {
    uvec3 q = uvec3(cell) * uvec3(1597334673u, 3812015801u, 2798796415u);
    uint n = (q.x ^ q.y ^ q.z ^ (noise_seed * 0x9E3779B9u)) * 1597334673u;
    n = (n ^ (n >> 16)) * 0x45d9f3bu;
    n ^= n >> 15;
    return normalize(vec3(n & 1023u, (n >> 10) & 1023u, (n >> 20) & 1023u) / 511.5 - 1.0 + 1e-4);
}

float gradient_noise(vec3 p, uint noise_seed) {
    ivec3 i = ivec3(floor(p));
    vec3 f = fract(p);
    vec3 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float result = 0.0;
    for (int k = 0; k < 8; k++) {
        ivec3 c = ivec3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        vec3 w = mix(1.0 - u, u, vec3(c));
        result += w.x * w.y * w.z * dot(gradient_at(i + c, noise_seed), f - vec3(c));
    }
    return result;
}

const mat3 OCTAVE_ROTATION = mat3(
    0.00, 0.80, 0.60, -0.80, 0.36, -0.48, -0.60, -0.48, 0.64
);

// Bruit fractal d'écart-type voisin de 1. `p` en longueurs d'onde ;
// `finest` = taille d'une cellule dans la même unité (octaves ignorées dessous).
float fractal(vec3 p, int octaves, float gain, float finest, uint noise_seed) {
    float amplitude = 1.0;
    float total = 0.0;
    float power = 0.0;
    float wavelength = 1.0;
    for (int i = 0; i < octaves; i++) {
        total += gradient_noise(p, noise_seed + uint(i) * 0x632BE5ABu) * amplitude;
        power += amplitude * amplitude;
        amplitude *= gain;
        wavelength *= 0.5;
        if (wavelength < finest * 1.5) break;
        p = OCTAVE_ROTATION * p * 2.03;
    }
    return total / (sqrt(power) * 0.26);
}

float angle_between(vec3 a, vec3 b) {
    return 2.0 * asin(clamp(length(a - b) * 0.5, 0.0, 1.0));
}

// x : distance à l'arc (rad), y : position le long de l'arc (0 à 1).
vec2 arc_distance(vec3 p, vec3 a, vec3 b) {
    vec3 normal = normalize(cross(a, b));
    vec3 q = normalize(p - normal * dot(p, normal));
    float span = max(angle_between(a, b), 1e-4);
    float along = atan(dot(cross(a, q), normal), dot(a, q)) / span;
    if (along < 0.0) return vec2(angle_between(p, a), 0.0);
    if (along > 1.0) return vec2(angle_between(p, b), 1.0);
    return vec2(asin(clamp(abs(dot(p, normal)), 0.0, 1.0)), along);
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }
    vec3 unit = pg_cell_unit_vector(pixel, params.width, params.height);
    vec3 p = pg_noise_rotate(unit);
    vec3 p_km = p * params.radius_km;
    float cell_km = sqrt(pg_cell_area_km2(params.width, params.height, params.radius_km));
    uint seed = params.seed;

    // === CROÛTE ANCIENNE ===
    float broad = fractal(p * 1.7, 4, 0.55, 0.0, seed + 11u);
    float local = fractal(p_km / 22.0, 5, 0.62, cell_km / 22.0, seed + 101u);
    float edge = fractal(p * 5.0, 5, 0.6, 0.0, seed + 211u);
    float fine_edge = fractal(p_km / 14.0, 4, 0.6, cell_km / 14.0, seed + 307u);

    float height = 620.0 * broad;
    float smoothness = 0.0;   // plaines jeunes : relief local effacé
    uint units = 0u;

    // === CONTRASTE ENTRE HÉMISPHÈRES (Mars) ===
    // Un tiers de basses terres lisses : dot(axe, point) est uniforme sur la
    // sphère, donc le seuil 1/3 laisse un tiers de la surface au-dessus.
    if (params.lowland_axis.w > 0.0) {
        float side = dot(unit, params.lowland_axis.xyz) + 0.10 * edge + 0.05 * broad;
        float low = smoothstep(0.24, 0.42, side);
        height += params.lowland_axis.w * (0.36 - low);
        smoothness = 0.72 * low;
    }
    if (params.rise.w > 0.0) {
        float d = angle_between(unit, params.rise.xyz) * (1.0 + 0.10 * edge);
        height += params.rise.w * exp(-d * d / 0.18);
    }

    if (params.thin_side.w > 0.0) {
        // Croûte plus mince, donc plus basse, sur une face (Lune : 2 km).
        height += 550.0 - 1500.0 * smoothstep(-0.30, 0.85, dot(unit, params.thin_side.xyz) + 0.12 * broad);
        height += 150.0 * edge;
    }

    // === FORMES, DE LA PLUS ANCIENNE À LA PLUS RÉCENTE ===
    for (uint i = 0u; i < params.feature_count; i++) {
        Feature f = features[i];
        if (f.c.x == KIND_CANYON) {
            vec2 arc = arc_distance(unit, f.a.xyz, f.b.xyz);
            float half_width = f.a.w * (0.45 + 0.55 * sin(PG_PI * clamp(arc.y * 0.9 + 0.05, 0.0, 1.0)));
            float distance_km = arc.x * params.radius_km;
            if (distance_km > half_width * 3.0) continue;
            float x = distance_km / half_width + 0.20 * fine_edge + 0.10 * edge;
            float cut = 1.0 - smoothstep(0.62, 1.05, x);
            // Fond plat : le fossé efface le relief qu'il traverse.
            height -= f.b.w * cut;
            smoothness = max(smoothness, 0.6 * cut);
            if (cut > 0.45) units |= DRY_CANYON;
            continue;
        }
        float distance_km = angle_between(unit, f.a.xyz) * params.radius_km;
        float x = distance_km / f.a.w;
        if (x > 2.6) continue;
        if (f.c.x == KIND_SHIELD) {
            // Volcan bouclier : longue pente douce, caldeira au sommet.
            x *= 1.0 + 0.05 * edge;
            float cone = pow(max(1.0 - x, 0.0), 1.25);
            float caldera = 1.0 - smoothstep(0.07, 0.12, x);
            height += f.b.w * (cone - 0.16 * caldera);
            smoothness = max(smoothness, 0.6 * smoothstep(1.0, 0.8, x));
            continue;
        }
        // Bassin d'impact : fond large et plat, rempart, éjectas.
        x *= 1.0 + 0.055 * edge + 0.02 * fine_edge;
        float inside = 1.0 - smoothstep(0.72, 1.02, x);
        height = mix(height, height * 0.30, inside);
        float floor_shape = 1.0 - smoothstep(0.38, 1.0, x);
        height -= f.b.w * floor_shape;
        float rim = exp(-pow((x - 1.04) / 0.11, 2.0));
        float ejecta = x > 1.0 ? pow(x, -3.0) * (1.0 - smoothstep(1.7, 2.6, x)) : 0.0;
        height += f.b.w * (0.20 * rim + 0.12 * ejecta);
        // L'impact efface les plaines et les fossés plus anciens.
        if (x < 1.0) units = 0u;
        if (f.c.y > 0.0 && x < 1.5) {
            // Lave montée jusqu'à une cote constante : la rive suit le relief.
            // Hors du bassin, la cote plonge : la lave ne déborde pas en falaise.
            float level = -f.b.w * (1.0 - f.c.y + 1.5 * smoothstep(0.95, 1.45, x));
            height += 0.05 * f.b.w * fine_edge * (1.0 - smoothstep(1.0, 1.4, x));
            if (height < level) {
                height = level;
                smoothness = 0.95;
                units |= DRY_LAVA;
            }
        }
    }

    // === ÉPANCHEMENTS DE LA FACE MINCE (Lune : océan des Tempêtes) ===
    // Hors des bassins, la lave noie aussi les terrains bas de cette face.
    if (params.thin_side.w > 0.0) {
        float side = dot(unit, params.thin_side.xyz) + 0.16 * edge + 0.10 * broad;
        float level = params.maria_level_m - 5000.0 * (1.0 - smoothstep(0.0, 0.62, side));
        if (height < level) {
            height = level;
            smoothness = 0.95;
            units |= DRY_LAVA;
        }
    }

    // Terrains tantôt chaotiques, tantôt adoucis par la poussière.
    float ruggedness = mix(0.35, 1.0, smoothstep(-1.1, 1.0, edge + 0.6 * broad));
    height += (250.0 * local) * ruggedness * params.roughness * (1.0 - smoothness);
    height -= params.datum_m;

    vec4 geo;
    geo.r = height;
    geo.g = clamp(0.55 + 0.10 * broad + ((units & DRY_LAVA) != 0u ? 0.20 : 0.0) - 0.15 * smoothness, 0.0, 1.0);
    geo.b = dry_encode(units, 0.0);
    geo.a = 0.0;
    imageStore(geo_texture, pixel, geo);
}
