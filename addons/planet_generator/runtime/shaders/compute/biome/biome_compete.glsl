#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/biome/biome_niche.glslinc"

// ============================================================================
// BIOMES, PASSES SUIVANTES : CONCURRENCE ENTRE VOISINS
// ============================================================================
// Sélection naturelle des biomes. À chaque génération, les biomes présents
// autour d'une cellule tentent de s'y installer. Le vainqueur est celui qui
// additionne la meilleure aptitude à l'habitat et le plus grand nombre de
// voisins (graines, ombrage, humidité entretenue par le couvert) :
// - au cœur d'une niche, l'aptitude décide et rien ne bouge ;
// - entre deux biomes presque aussi aptes, le voisinage décide : les îlots
//   sans raison d'être disparaissent, la frontière se cale là où l'habitat
//   change vraiment (rupture de pente, fond de vallée, versant) ;
// - un fort dénivelé freine la dispersion : crêtes et falaises séparent les
//   territoires.
// Berges, plaines inondables et oasis dépendent de l'eau et non de leurs
// voisins : elles ne participent pas à la concurrence. Terre, mer et eau
// douce n'échangent jamais de biome.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === SET 0 : TEXTURES ===
layout(set = 0, binding = 0, r32ui) uniform readonly uimage2D biome_id_in;
layout(set = 0, binding = 1, r32ui) uniform writeonly uimage2D biome_id_out;
layout(set = 0, binding = 2, rgba16f) uniform readonly image2D biome_habitat;     // R=°C, G=indice d'humidité, B=milieux
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D biome_colored;
layout(set = 0, binding = 4, r8ui) uniform readonly uimage2D water_mask;
layout(set = 0, binding = 5, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 6, rgba32f) uniform readonly image2D climate_physics;   // G=demi-amplitude °C

// === SET 1 : PARAMÈTRES ===
layout(push_constant, std430) uniform CompeteParams {
    uint width;
    uint height;
    uint atmosphere_type;
    uint last_pass;          // 1 : écrire aussi la couleur du biome
    float radius_km;
    float pad_a;
    float pad_b;
    float pad_c;
};

// Poids du voisinage face à l'aptitude (l'aptitude relative vaut 1 pour le
// biome le mieux adapté). Plus haut : territoires plus vastes et plus simples.
const float NEIGHBOR_WEIGHT = 0.42;
// Portée de la dispersion (km) et dénivelé qui la freine (m).
const float DISPERSAL_KM = 1.8;
const float BARRIER_M = 120.0;
const int MAX_RIVALS = 6;
// Trois couronnes de huit voisins.
const int NEIGHBOR_COUNT = 24;

// Directions des voisins, calculées une fois par groupe de travail.
shared vec2 neighbor_directions[NEIGHBOR_COUNT];

void main() {
    if (gl_LocalInvocationIndex < uint(NEIGHBOR_COUNT)) {
        int k = int(gl_LocalInvocationIndex);
        float angle = (float(k) + 0.5 * float((k / 8) & 1)) * PG_TAU / 8.0;
        neighbor_directions[k] = vec2(cos(angle), sin(angle));
    }
    barrier();
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(width) || pixel.y >= int(height)) {
        return;
    }
    uint water = imageLoad(water_mask, pixel).r;
    if (is_waterless_planet_type(atmosphere_type)) {
        water = 0u;
    }
    uint resident = imageLoad(biome_id_in, pixel).r;
    uint winner = resident;
    
    const uint AZONAL = FLAG_RIPARIAN | FLAG_WETLAND | FLAG_OASIS | GEOLOGY_FLAGS;
    bool settled = resident >= biome_count
        || (biomes[resident].climate_flags & AZONAL) != 0u;
    if (!settled) {
        vec2 cell_km = max(pg_cell_size_km(pixel, width, height, radius_km), vec2(0.05));
        float grid_km = sqrt(cell_km.x * cell_km.y);
        float elevation = imageLoad(geo_texture, pixel).r;
        uint rivals[MAX_RIVALS];
        float support[MAX_RIVALS];
        rivals[0] = resident;
        support[0] = 0.6;
        int rival_count = 1;
        float total = 0.6;
        // Sans autre biome autour, le résident reste : ni relief ni aptitude à lire.
        ivec2 neighbors[NEIGHBOR_COUNT];
        bool contested = false;
        // Au moins une cellule d'écart entre deux couronnes.
        for (int k = 0; k < NEIGHBOR_COUNT; k++) {
            int ring = k / 8;
            float distance_km = max(DISPERSAL_KM * float(ring + 1) / 3.0, grid_km * float(ring + 1));
            vec2 offset = neighbor_directions[k] * distance_km / cell_km;
            offset.x = clamp(offset.x, -float(width) * 0.25, float(width) * 0.25);
            neighbors[k] = pg_wrap_cell(pixel + ivec2(round(offset)), width, height);
            contested = contested || imageLoad(biome_id_in, neighbors[k]).r != resident;
        }
        for (int k = 0; contested && k < NEIGHBOR_COUNT; k++) {
            int ring = k / 8;
            ivec2 q = neighbors[k];
            uint q_water = is_waterless_planet_type(atmosphere_type) ? 0u : imageLoad(water_mask, q).r;
            if (q_water != water) continue;
            uint id = imageLoad(biome_id_in, q).r;
            if (id >= biome_count || (biomes[id].climate_flags & AZONAL) != 0u) continue;
            float climb = abs(imageLoad(geo_texture, q).r - elevation);
            float weight = exp(-climb / BARRIER_M) / float(ring + 1);
            total += weight;
            int slot = -1;
            for (int j = 0; j < rival_count; j++) {
                if (rivals[j] == id) slot = j;
            }
            if (slot < 0 && rival_count < MAX_RIVALS) {
                slot = rival_count++;
                rivals[slot] = id;
                support[slot] = 0.0;
            }
            if (slot >= 0) support[slot] += weight;
        }
        if (rival_count > 1) {
            vec4 habitat = imageLoad(biome_habitat, pixel);
            ClimateContext ctx = habitat_context(habitat.r, habitat.g,
                imageLoad(climate_physics, pixel).g, uint(habitat.b + 0.5),
                atmosphere_type == TYPE_TERRAN);
            float fitness[MAX_RIVALS];
            float best_fitness = 0.0;
            for (int j = 0; j < rival_count; j++) {
                fitness[j] = biome_fitness(biomes[rivals[j]], habitat.r, habitat.g, elevation,
                    water != 0u, water == 2u, water == 1u, atmosphere_type, ctx, 1.0);
                best_fitness = max(best_fitness, fitness[j]);
            }
            float best_strength = -1.0;
            for (int j = 0; j < rival_count; j++) {
                if (fitness[j] <= 0.0) continue;
                float strength = fitness[j] / best_fitness + NEIGHBOR_WEIGHT * support[j] / total;
                if (strength > best_strength) {
                    best_strength = strength;
                    winner = rivals[j];
                }
            }
        }
    }
    
    imageStore(biome_id_out, pixel, uvec4(winner, 0u, 0u, 0u));
    if (last_pass != 0u) {
        // Rouge vif : aucun biome défini pour ce type de planète.
        imageStore(biome_colored, pixel,
            winner < biome_count ? biomes[winner].color : vec4(1.0, 0.0, 0.0, 1.0));
    }
}
