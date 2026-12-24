#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/ressources/resource_context.glslinc"

// ============================================================================
// RESOURCES SHADER - Gisements placés selon leur contexte géologique (L12)
// ============================================================================
// Pour chaque cellule, le shader évalue 17 contextes (arc de subduction,
// collision, rift, dorsale, craton, bassin sédimentaire, plateau continental,
// talus, plaine abyssale, latérite, évaporites, placers, tourbière,
// volcanisme, littoral, désert, croûte commune) à partir des plaques, du
// relief, du climat, du débit des rivières et du masque d'eau. Chaque
// ressource (table PGResourceGeology) combine jusqu'à trois contextes
// pondérés ; un bruit de district propre à la ressource découpe ensuite des
// gisements dans les zones favorables, avec une couverture qui dépend de son
// abondance crustale.
//
// Sorties :
//   resources_texture (RGBA8UI) : ressource dominante, compatible avec
//     l'existant. R = id (255 = aucune), G = teneur, B = position dans le
//     district, A = opacité de rendu.
//   resources_multi_texture (RGBA16UI) : jusqu'à quatre ressources par
//     cellule, triées par teneur décroissante. Chaque canal vaut
//     (id << 8) | teneur, 0 = emplacement vide (teneur 0).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D climate_texture;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D plates_texture;
layout(set = 0, binding = 3, r32f) uniform readonly image2D river_flux_texture;
layout(set = 0, binding = 4, r8ui) uniform readonly uimage2D water_mask_texture;
layout(set = 0, binding = 5, rgba8ui) uniform writeonly uimage2D resources_texture;
layout(set = 0, binding = 6, rgba16ui) uniform writeonly uimage2D resources_multi_texture;

// Table PGResourceGeology.build_gpu_table() : 3 vec4 par ressource.
//   a = (ctx0, ctx1, ctx2, flags), b = (w0, w1, w2, max_grade),
//   c = (district_size_km, coverage, 0, 0)
layout(set = 0, binding = 7, std430) readonly buffer ResourceTable {
    vec4 rows[];
} table;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    uint seed;
    uint planet_type;
    float sea_level;
    float radius_km;         // rayon physique : toutes les échelles sont en km
    float global_richness;
    float flux_lo;
    float flux_hi;
    uint resource_count;
    uint padding0;
    uint padding1;
} params;

const uint NEEDS_FOSSIL_LIFE = 1u;
const uint NEEDS_ACTIVE_LIFE = 2u;
const uint TYPE_TERRAN = 0u;
const uint TYPE_DEAD = 4u;
const int SLOT_COUNT = 4;

// ----------------------------------------------------------------------------
// Bruit : hash entier et value noise 3D sur la sphère (un hash par coin).
// ----------------------------------------------------------------------------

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

// Deux octaves, valeur ramenée sur une loi proche de l'uniforme pour que le
// seuil de couverture corresponde à une fraction de surface.
float district_noise(vec3 p, uint s) {
    float n = value_noise(p, s) * 0.68 + value_noise(p * 2.31 + vec3(17.3), s ^ 0x9e3779b9u) * 0.32;
    // Étire la distribution centrée (écart-type ~0,17) vers [0, 1].
    return clamp(0.5 + (n - 0.5) * 2.1, 0.0, 1.0);
}

// ----------------------------------------------------------------------------
// Lecture du voisinage
// ----------------------------------------------------------------------------

float height_at(ivec2 cell) {
    return imageLoad(geo_texture, pg_wrap_cell(cell, params.width, params.height)).r;
}

uint water_at(ivec2 cell) {
    return imageLoad(water_mask_texture, pg_wrap_cell(cell, params.width, params.height)).r;
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);
    vec4 climate = imageLoad(climate_texture, pixel);
    float boundary = imageLoad(plates_texture, pixel).a;
    float flux = imageLoad(river_flux_texture, pixel).r;
    uint water_type = imageLoad(water_mask_texture, pixel).r;

    float elevation = geo.r;
    // Les contextes attendent des terres au-dessus de la mer. Les mondes sans
    // vie comptent l'altitude depuis la surface moyenne : on la ramène au-dessus
    // de leurs basses terres.
    float rel = elevation - params.sea_level;
    if (params.planet_type == 3u || params.planet_type == 5u) rel = max(rel + 1200.0, 0.0);
    bool ocean = rc_is_ocean(water_type);
    float depth = ocean ? max(params.sea_level - elevation, 0.0) : 0.0;

    // Relief local : dénivelé entre voisins à 2 km, en m/km.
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

    // Côte : une cellule d'eau salée et une de terre à moins de 4 km.
    float coast = 0.0;
    if (!ocean || depth < 60.0) {
        bool want_ocean = !ocean;
        // Recherche jusqu'à 4 km (au moins une cellule sur grille grossière).
        float step_km = max(min(cell_km.x, cell_km.y), 1e-3);
        int reach = clamp(int(ceil(4.0 / step_km)), 1, 4);
        for (int k = 1; k <= reach; k++) {
            int d = k;
            bool hit = rc_is_ocean(water_at(pixel + ivec2(d, 0))) == want_ocean
                || rc_is_ocean(water_at(pixel + ivec2(-d, 0))) == want_ocean
                || rc_is_ocean(water_at(pixel + ivec2(0, d))) == want_ocean
                || rc_is_ocean(water_at(pixel + ivec2(0, -d))) == want_ocean;
            if (hit) {
                coast = 1.0 - clamp(float(k - 1) * step_km / 4.0, 0.0, 0.8);
                break;
            }
        }
    }

    vec3 p = pg_cell_sphere_point(pixel, params.width, params.height, params.radius_km);
    // Boucliers anciens : environ 40 % des intérieurs de plaques, en noyaux de
    // la taille d'un continent (au plus 1500 km).
    float shield_km = clamp(params.radius_km * 0.6, 40.0, 1500.0);
    float shield = smoothstep(0.52, 0.62, district_noise(p * (1.0 / shield_km), params.seed ^ 0x5e1d0u));

    float ctx[CTX_COUNT];
    rc_compute_contexts(
        ctx, rel, depth, ocean, relief, coast, boundary,
        climate.r, rc_humidity(climate.g), flux,
        params.flux_lo, params.flux_hi, params.planet_type, shield
    );

    // Léger domain warping commun (échelle ~60 km) pour casser les contours.
    vec3 warp = vec3(
        value_noise(p * (1.0 / 60.0), params.seed ^ 0x51u),
        value_noise(p * (1.0 / 60.0) + vec3(31.7), params.seed ^ 0x52u),
        value_noise(p * (1.0 / 60.0) + vec3(-17.1), params.seed ^ 0x53u)
    ) - 0.5;
    vec3 wp = p + warp * 18.0;

    bool fossil_life = params.planet_type == TYPE_TERRAN || params.planet_type == TYPE_DEAD;
    bool active_life = params.planet_type == TYPE_TERRAN;

    uint slot_id[SLOT_COUNT];
    float slot_grade[SLOT_COUNT];
    float slot_noise = 0.0;
    for (int s = 0; s < SLOT_COUNT; s++) {
        slot_id[s] = 255u;
        slot_grade[s] = 0.0;
    }

    uint count = min(params.resource_count, 255u);
    for (uint i = 0u; i < count; i++) {
        vec4 ra = table.rows[i * 3u];
        vec4 rb = table.rows[i * 3u + 1u];
        vec4 rc = table.rows[i * 3u + 2u];

        uint flags = uint(ra.w);
        if ((flags & NEEDS_ACTIVE_LIFE) != 0u && !active_life) continue;
        if ((flags & NEEDS_FOSSIL_LIFE) != 0u && !fossil_life) continue;

        float suit = 0.0;
        for (int k = 0; k < 3; k++) {
            int c = int(ra[k]);
            if (c >= 0) {
                suit = max(suit, ctx[c] * rb[k]);
            }
        }
        if (suit < 0.05) continue;

        float grade_max = rb.w;
        // Une ressource ne peut entrer dans le classement que si sa teneur
        // maximale possible dépasse le plus faible emplacement occupé.
        if (suit * grade_max * params.global_richness <= slot_grade[SLOT_COUNT - 1]) continue;

        uint rseed = hash_u(params.seed ^ (i * 0x9e3779b9u + 0x2545f491u));
        float size_km = clamp(rc.x, 1.0, max(params.radius_km * 0.5, 12.0));
        float coverage = clamp(rc.y * params.global_richness, 0.005, 0.95);
        float n = district_noise(wp * (1.0 / size_km), rseed);
        float threshold = 1.0 - coverage;
        float district = smoothstep(threshold, min(threshold + 0.12, 1.0), n);
        if (district <= 0.0) continue;

        float grade = clamp(suit * district * grade_max * params.global_richness, 0.0, 1.0);
        if (grade < 0.02) continue;

        // Insertion triée dans les quatre emplacements.
        int pos = SLOT_COUNT;
        for (int s = SLOT_COUNT - 1; s >= 0; s--) {
            if (grade > slot_grade[s]) pos = s;
        }
        if (pos < SLOT_COUNT) {
            for (int s = SLOT_COUNT - 1; s > pos; s--) {
                slot_grade[s] = slot_grade[s - 1];
                slot_id[s] = slot_id[s - 1];
            }
            slot_grade[pos] = grade;
            slot_id[pos] = i;
            if (pos == 0) slot_noise = clamp((n - threshold) / max(coverage, 1e-3), 0.0, 1.0);
        }
    }

    uvec4 multi = uvec4(0u);
    for (int s = 0; s < SLOT_COUNT; s++) {
        if (slot_id[s] != 255u) {
            uint g = clamp(uint(round(slot_grade[s] * 255.0)), 1u, 255u);
            multi[s] = (slot_id[s] << 8) | g;
        }
    }
    imageStore(resources_multi_texture, pixel, multi);

    if (slot_id[0] != 255u) {
        float grade = slot_grade[0];
        float alpha = smoothstep(0.0, 0.3, grade);
        imageStore(resources_texture, pixel, uvec4(
            slot_id[0],
            clamp(uint(round(grade * 255.0)), 1u, 255u),
            uint(round(slot_noise * 255.0)),
            clamp(uint(round(alpha * 255.0)), 1u, 255u)
        ));
    } else {
        imageStore(resources_texture, pixel, uvec4(255u, 0u, 0u, 0u));
    }
}
