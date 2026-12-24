#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/dry_geology.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/biome/biome_niche.glslinc"

// ============================================================================
// BIOMES, PASSE 1 : HABITAT ET PREMIER OCCUPANT
// ============================================================================
// Le climat (L10) varie doucement : lu tel quel, il donne des biomes en bandes
// lisses, et un bruit ajouté par-dessus donne des taches. Ici, c'est le terrain
// qui découpe les frontières. Pour chaque cellule on calcule l'habitat réel :
// - position dans le relief à quatre échelles (1,5 à 24 km) : l'eau et les
//   sols fins se concentrent dans les creux, les crêtes se drainent ;
// - pente et exposition : un versant tourné vers l'équateur est plus chaud et
//   plus sec que le versant opposé ;
// - rivage, berges et plaines d'inondation, par distance et dénivelé réels ;
// - une faible variation des sols (bruit fractal jusqu'à la cellule), seule
//   part aléatoire, qui ne sert que là où le relief est plat.
// Le biome le plus apte à cet habitat est le premier occupant. La concurrence
// entre voisins (biome_compete.glsl) fixe ensuite les territoires.
//
// Entrées : température annuelle (climate.R), indice I = P / (P + 1000 mm)
// (climate.G), saisons et subsidence (climate_physics), débit, altitude, eau.
// Les rivières elles-mêmes restent une couche superposée (river_biome_id).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === SET 0 : TEXTURES D'ENTRÉE ===
layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;       // R=height, G=bedrock, B=sediment, A=water_height
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D climate_texture;   // R=temperature, G=humidity, B=windX, A=windY
layout(set = 0, binding = 2, r8ui) uniform readonly uimage2D water_mask;          // 0=terre, 1=eau salée, 2=eau douce
layout(set = 0, binding = 3, r32f) uniform readonly image2D river_flux;           // Débit (ripisylves, zones humides)

// === SET 0 : TEXTURES DE SORTIE ===
layout(set = 0, binding = 4, r32ui) uniform writeonly uimage2D biome_id;          // ID du biome
layout(set = 0, binding = 5, rgba16f) uniform writeonly image2D biome_habitat;    // R=°C, G=indice d'humidité, B=milieux (HABITAT_*)
layout(set = 0, binding = 6, rgba32f) uniform readonly image2D climate_physics;   // R=P mm/an, G=demi-amplitude °C, A=ascendance cm/s

// === SET 1 : PARAMÈTRES ===
layout(push_constant, std430) uniform BiomeParams {
    uint width;
    uint height;
    uint atmosphere_type;    // 0=Terran, 1=Toxic, 2=Volcanic, 3=NoAtmo, 4=Dead, 5=Sterile
    uint seed;
    float sea_level;
    float radius_km;                // Rayon physique (distances en km)
    float river_fleuve_threshold;   // Débit d'un fleuve : ripisylve, plaine inondable
    float pad_a;
};

// === BRUIT DES SOLS ===

vec3 soil_gradient(ivec3 cell, uint noise_seed) {
    uvec3 q = uvec3(cell) * uvec3(1597334673u, 3812015801u, 2798796415u);
    uint n = (q.x ^ q.y ^ q.z ^ (noise_seed * 0x9E3779B9u)) * 1597334673u;
    n = (n ^ (n >> 16)) * 0x45d9f3bu;
    n ^= n >> 15;
    return normalize(vec3(n & 1023u, (n >> 10) & 1023u, (n >> 20) & 1023u) / 511.5 - 1.0 + 1e-4);
}

float soil_gradient_noise(vec3 p, uint noise_seed) {
    ivec3 i = ivec3(floor(p));
    vec3 f = fract(p);
    vec3 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float result = 0.0;
    for (int k = 0; k < 8; k++) {
        ivec3 c = ivec3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        vec3 w = mix(1.0 - u, u, vec3(c));
        result += w.x * w.y * w.z * dot(soil_gradient(i + c, noise_seed), f - vec3(c));
    }
    return result;
}

const mat3 SOIL_OCTAVE_ROTATION = mat3(
    0.00, 0.80, 0.60, -0.80, 0.36, -0.48, -0.60, -0.48, 0.64
);

// fBm en km, écart-type voisin de 1. Les octaves plus fines que la cellule
// sont ignorées (grilles grossières du pipeline tuilé et des aperçus).
float soil_fbm(vec3 p_km, float wavelength_km, float cell_km, uint noise_seed) {
    vec3 p = p_km / wavelength_km;
    float amplitude = 1.0;
    float total = 0.0;
    float power = 0.0;
    for (int i = 0; i < 6; i++) {
        total += soil_gradient_noise(p, noise_seed + uint(i) * 0x632BE5ABu) * amplitude;
        power += amplitude * amplitude;
        amplitude *= 0.66;
        wavelength_km *= 0.5;
        if (wavelength_km < cell_km * 1.5) break;
        p = SOIL_OCTAVE_ROTATION * p * 2.03;
    }
    return total / (sqrt(power) * 0.26);
}

// === HABITAT ===

// Influence du terrain sur l'eau du sol et la chaleur reçue.
const float RELIEF_MOISTURE = 0.075;     // écart d'indice entre crête et creux
const float VALLEY_MOISTURE = 0.110;     // gain au bord d'un cours d'eau pérenne
const float SLOPE_DRAINAGE = 0.030;      // perte d'un versant raide
const float ASPECT_WARMING_C = 1.6;      // adret - replat, pente forte
const float ASPECT_DRYING = 0.020;
const float MAX_TERRAIN_DRYING = 0.085;  // une falaise n'est pas un désert
const float SOIL_MOISTURE = 0.012;       // écart-type
const float SOIL_WARMTH_C = 0.35;        // écart-type

const float VALLEY_REACH_KM = 3.6;
const float BEACH_REACH_KM = 1.3;
const float RIPARIAN_MAX_REACH_KM = 2.6;

float land_height(ivec2 cell) {
    return max(imageLoad(geo_texture, pg_wrap_cell(cell, width, height)).r, sea_level);
}

// Position dans le relief, de -1 (fond de vallée) à +1 (crête), moyenne de
// quatre échelles. Chaque écart est rapporté au relief local : une plaine a
// ses creux et ses bosses au même titre qu'un massif, en plus discret.
float relief_position(ivec2 pixel, float center, vec2 cell_km) {
    const float RADII_KM[4] = float[](1.5, 4.0, 10.0, 24.0);
    const int SAMPLES[4] = int[](8, 10, 12, 16);
    const float WEIGHTS[4] = float[](0.24, 0.30, 0.28, 0.18);
    float grid_km = sqrt(cell_km.x * cell_km.y);
    float position = 0.0;
    float weight_sum = 0.0;
    for (int ring = 0; ring < 4; ring++) {
        if (ring < 3 && RADII_KM[ring] < grid_km * 0.9) continue;
        float radius = max(RADII_KM[ring], grid_km);
        float mean = 0.0;
        float spread = 0.0;
        for (int k = 0; k < SAMPLES[ring]; k++) {
            float angle = (float(k) + 0.37 * float(ring)) * PG_TAU / float(SAMPLES[ring]);
            // Rayon alterné : couvre une couronne et non un seul cercle.
            float reach = radius * ((k & 1) == 0 ? 1.0 : 0.68);
            vec2 offset = vec2(cos(angle), sin(angle)) * reach / cell_km;
            offset.x = clamp(offset.x, -float(width) * 0.25, float(width) * 0.25);
            float sample_height = land_height(pixel + ivec2(round(offset)));
            mean += sample_height;
            spread += abs(sample_height - center);
        }
        mean /= float(SAMPLES[ring]);
        spread /= float(SAMPLES[ring]);
        position += WEIGHTS[ring] * (center - mean) / (spread + 5.0 + 2.0 * radius);
        weight_sum += WEIGHTS[ring];
    }
    return clamp(position / weight_sum, -1.0, 1.0);
}

// Eau apportée par le réseau de vallées, de 0 (versant) à 1 (bord de fleuve).
// Le débit d'amont décroît avec la distance et la hauteur au-dessus du lit :
// les milieux humides remontent le réseau en ramifications.
float valley_water(ivec2 pixel, float elevation, vec2 cell_km) {
    int rx = clamp(int(round(VALLEY_REACH_KM / cell_km.x)), 1, 4);
    int ry = clamp(int(round(VALLEY_REACH_KM / cell_km.y)), 1, 4);
    float best = 0.0;
    for (int dy = -ry; dy <= ry; dy++) {
        for (int dx = -rx; dx <= rx; dx++) {
            ivec2 q = pg_wrap_cell(pixel + ivec2(dx, dy), width, height);
            float flow = imageLoad(river_flux, q).r / river_fleuve_threshold;
            // Du petit affluent (1/256 du débit d'un fleuve) au fleuve.
            float stream = clamp((log2(max(flow, 1e-6)) + 8.0) / 9.0, 0.0, 1.0);
            if (stream <= best) continue;
            float distance_km = length(vec2(dx, dy) * cell_km);
            float rise = max(elevation - land_height(q), 0.0);
            float fade = 1.0 - distance_km / (VALLEY_REACH_KM * (0.45 + 0.75 * stream))
                - rise / 260.0;
            best = max(best, stream * min(fade, 1.0));
        }
    }
    return best;
}

// === MAIN ===
void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(width) || pixel.y >= int(height)) {
        return;
    }
    
    // === LECTURE DES DONNÉES D'ENTRÉE ===
    vec4 climate = imageLoad(climate_texture, pixel);
    vec4 physics = imageLoad(climate_physics, pixel);
    vec4 geo = imageLoad(geo_texture, pixel);
    float elevation = geo.r;                             // m
    float habitat_temp = climate.r;                      // °C
    float habitat_humid = climate.g;                     // indice 0-1
    uint habitat_flags = dry_world(atmosphere_type)
        ? dry_units(geo.b) << HABITAT_GEOLOGY_SHIFT : 0u;
    
    // water_mask fait foi après l'hydrologie : 0 terre, 1 eau salée, 2 eau
    // douce. Ni eau liquide ni humidité sur un monde sans atmosphère.
    bool airless_planet = is_airless_planet_type(atmosphere_type);
    uint water_type = is_waterless_planet_type(atmosphere_type)
        ? 0u : imageLoad(water_mask, pixel).r;
    bool is_water = water_type > 0u;
    bool is_freshwater = water_type == 2u;
    bool is_saltwater = water_type == 1u;
    bool use_seasons = atmosphere_type == TYPE_TERRAN;
    
    vec2 cell_km = max(pg_cell_size_km(pixel, width, height, radius_km), vec2(0.05));
    float grid_km = sqrt(cell_km.x * cell_km.y);
    bool has_rivers = river_fleuve_threshold > 0.0 && river_fleuve_threshold < 1.0e19;
    
    // === SOLS ===
    vec3 p_km = pg_cell_sphere_point(pixel, width, height, radius_km);
    float soil = soil_fbm(p_km, 26.0, grid_km, seed ^ 0x3C6EF372u);
    float warmth = soil_fbm(p_km + vec3(311.0, 17.0, 93.0), 26.0, grid_km, seed ^ 0x1B873593u);
    habitat_temp += warmth * SOIL_WARMTH_C;
    
    if (airless_planet) {
        habitat_humid = 0.0;
    } else {
        habitat_humid += soil * SOIL_MOISTURE;
    }
    
    // === RELIEF ===
    float position = 0.0;
    if (!is_water && !airless_planet) {
        position = relief_position(pixel, elevation, cell_km);
        float hx = land_height(pixel + ivec2(1, 0)) - land_height(pixel - ivec2(1, 0));
        float hy = land_height(pixel + ivec2(0, 1)) - land_height(pixel - ivec2(0, 1));
        vec2 gradient = vec2(hx / (2.0 * cell_km.x), hy / (2.0 * cell_km.y)) / 1000.0; // m/m, +y = sud
        float slope = length(gradient);
        // Pente descendant vers l'équateur : plein soleil. L'effet s'annule à
        // l'équateur et culmine aux latitudes moyennes.
        float sin_lat = pg_cell_sin_latitude(pixel, width, height);
        float sun_exposure = -gradient.y * sign(sin_lat) / 0.12;
        sun_exposure = clamp(sun_exposure, -1.0, 1.0)
            * 2.0 * abs(sin_lat) * sqrt(max(1.0 - sin_lat * sin_lat, 0.0));
        // Un sol n'a de l'eau à redistribuer que s'il pleut : dans un désert
        // absolu comme en forêt détrempée, crêtes et creux se ressemblent.
        float available = 4.0 * habitat_humid * (1.0 - habitat_humid);
        habitat_humid -= available * min(RELIEF_MOISTURE * position
            + SLOPE_DRAINAGE * smoothstep(0.03, 0.30, slope)
            + ASPECT_DRYING * sun_exposure, MAX_TERRAIN_DRYING);
        if (has_rivers) {
            habitat_humid += min(available + 0.15, 1.0) * VALLEY_MOISTURE
                * valley_water(pixel, elevation, cell_km);
        }
        habitat_temp += ASPECT_WARMING_C * sun_exposure;
    }
    habitat_humid = clamp(habitat_humid, 0.0, 1.0);
    
    // === MILIEUX PARTICULIERS ===
    // Climat méditerranéen (Cs) : bord polaire de la subsidence subtropicale,
    // hivers doux. Faute de saisonnalité des pluies, la subsidence annuelle
    // sert d'indicateur de l'été sec. Il se limite au flanc polaire (vents
    // d'ouest déjà établis) et aux régions sous influence maritime (côtes
    // ouest, 30-45° sur Terre). Ces champs viennent de la grille
    // atmosphérique grossière : leurs seuils sont modulés par le terrain,
    // sinon la limite serait une ligne droite.
    if (use_seasons) {
        float ragged = soil_fbm(p_km + vec3(59.0, 211.0, 7.0), 70.0, grid_km, seed ^ 0x5BD1E995u);
        // Les creux froids et arrosés échappent au climat méditerranéen.
        float shelter = 1.3 * ragged + 3.0 * position;
        if (physics.a <= -0.05 + 0.03 * shelter && climate.b + shelter >= 0.5
                && physics.g - 1.4 * shelter <= 11.0) {
            habitat_flags |= HABITAT_MEDITERRANEAN;
        }
    }
    if (use_seasons && is_freshwater) {
        // Petit point d'eau : aucune autre eau sur trois anneaux de seize
        // directions, le premier à OASIS_MAX_WIDTH_KM. Les anneaux suivants
        // écartent les bras étroits des grands lacs.
        vec2 pond_cell_km = pg_cell_size_km(pixel, width, height, radius_km);
        bool small_pond = true;
        for (int k = 0; k < 48 && small_pond; k++) {
            float angle = float(k) * 0.39269908;
            float distance_km = OASIS_MAX_WIDTH_KM * (1.0 + 0.5 * float(k / 16));
            ivec2 offset = ivec2(round(vec2(cos(angle), sin(angle)) * distance_km
                / max(pond_cell_km, vec2(0.05))));
            small_pond =
                imageLoad(water_mask, pg_wrap_cell(pixel + offset, width, height)).r == 0u;
        }
        if (small_pond) habitat_flags |= HABITAT_POND;
    }
    if (use_seasons && !is_water) {
        bool warm_enough = habitat_temp + physics.g >= 5.0;
        // Rivage : seules les terres basses proches de la mer sont des plages.
        bool scan_shore = elevation <= sea_level + 12.0;
        bool scan_banks = warm_enough && has_rivers;
        if (scan_shore || scan_banks) {
            // En forêt humide, la berge ne se distingue pas du reste ; en pays
            // sec, la nappe du fleuve porte seule la végétation.
            float rain = 1000.0 * habitat_humid / max(1.0 - habitat_humid, 0.005);
            float need = max(20.0 * habitat_temp + 280.0, 100.0);
            float contrast = 1.0 - smoothstep(1.0, 2.4, rain / need);
            int rx = clamp(int(ceil(RIPARIAN_MAX_REACH_KM / cell_km.x)), 1, 4);
            int ry = clamp(int(ceil(RIPARIAN_MAX_REACH_KM / cell_km.y)), 1, 4);
            for (int dy = -ry; dy <= ry; dy++) {
                for (int dx = -rx; dx <= rx; dx++) {
                    ivec2 q = pg_wrap_cell(pixel + ivec2(dx, dy), width, height);
                    float distance_km = length(vec2(dx, dy) * cell_km);
                    uint q_water = imageLoad(water_mask, q).r;
                    if (q_water == 1u) {
                        if (distance_km <= max(BEACH_REACH_KM + 0.35 * soil, grid_km)) {
                            habitat_flags |= HABITAT_COASTAL;
                        }
                        continue;
                    }
                    if (!scan_banks || q_water != 0u) continue;
                    float flow = imageLoad(river_flux, q).r / river_fleuve_threshold;
                    if (flow < 1.0) continue;
                    // Largeur du lit majeur : croît avec le débit, s'arrête
                    // au pied des versants.
                    float reach = min((0.35 + 0.45 * log2(flow) + 0.45 * soil) * contrast,
                        RIPARIAN_MAX_REACH_KM);
                    float rise = elevation - imageLoad(geo_texture, q).r;
                    float room = 1.0 - max(rise, 0.0) / (8.0 + 10.0 * distance_km);
                    if (contrast > 0.0 && (distance_km < 0.01 || distance_km <= reach * room)) {
                        habitat_flags |= HABITAT_RIPARIAN;
                    }
                    // Grand fleuve en plaine quasi plane : plaine inondable.
                    if (flow >= 2.0 && abs(rise) < 2.0 + 3.0 * distance_km
                            && distance_km <= 0.5 * log2(flow) + 0.6 * soil) {
                        habitat_flags |= HABITAT_WETLAND;
                    }
                }
            }
        }
    }
    
    ClimateContext climate_ctx = habitat_context(
        habitat_temp, habitat_humid, physics.g, habitat_flags, use_seasons);
    
    // === PREMIER OCCUPANT : LE BIOME LE PLUS APTE ===
    const uint NO_BIOME_FOUND = 0xFFFFFFFFu;
    uint best_id = NO_BIOME_FOUND;
    float best_fitness = 0.0;
    for (uint i = 0u; i < biome_count; i++) {
        float fitness = biome_fitness(
            biomes[i], habitat_temp, habitat_humid, elevation,
            is_water, is_freshwater, is_saltwater, atmosphere_type, climate_ctx, 0.0
        );
        if (fitness > best_fitness) {
            best_fitness = fitness;
            best_id = i;
        }
    }
    
    // === FALLBACK : Si aucun candidat, chercher le biome le plus proche ===
    if (best_id == NO_BIOME_FOUND) {
        // Recherche relaxée : ignorer les plages strictes, trouver le biome
        // le plus proche par distance normalisée (température + humidité + élévation)
        // Hors de toute niche connue, une crête sèche ne doit pas suffire à
        // faire basculer un climat humide vers le désert.
        float fallback_humid = airless_planet ? 0.0 : max(habitat_humid, climate.g - 0.03);
        float best_fallback_dist = 1e20;
        uint fallback_id = 0u;
        
        for (int strict_pass = 1; strict_pass >= 0 && best_fallback_dist >= 1e19; strict_pass--) {
        for (uint i = 0u; i < biome_count; i++) {
            BiomeData biome = biomes[i];
            
            // Filtrer par type de planète (obligatoire)
            uint planet_bit = 1u << atmosphere_type;
            if ((biome.planet_type_mask & planet_bit) == 0u) continue;
            
            // Les milieux azonaux ne servent jamais de repli.
            if ((biome.climate_flags & (FLAG_RIPARIAN | FLAG_WETLAND | GEOLOGY_FLAGS)) != 0u) continue;
            // Les contraintes saisonnières restent prioritaires en repli,
            // sauf si aucun biome ne les satisfait (évalué ci-dessous).
            if (strict_pass == 1 && !climate_flags_allow(biome.climate_flags, climate_ctx)) continue;

            // Filtrer par correspondance eau/terre (obligatoire)
            bool biome_needs_water = (biome.water_need > 0u);
            if (biome_needs_water != is_water) continue;
            
            // Si eau, vérifier le type d'eau
            if (is_water && biome_needs_water) {
                bool biome_fw = (biome.is_freshwater_only == 1u);
                bool biome_sw = (biome.is_saltwater_only == 1u);
                if (biome_fw && !is_freshwater) continue;
                if (biome_sw && is_freshwater) continue;
            }
            
            // Distance jusqu'à la frontière de chaque plage. L'ancienne
            // distance au centre, divisée par la largeur de l'intervalle,
            // avantageait fortement les biomes aux plages immenses : un pixel
            // tropical sans candidat pouvait ainsi devenir polaire.
            float temp_center = (biome.temp_min + biome.temp_max) * 0.5;
            float humid_center = (biome.humid_min + biome.humid_max) * 0.5;
            float elev_center = (biome.elev_min + biome.elev_max) * 0.5;

            float temp_range = max(biome.temp_max - biome.temp_min, 1.0);
            float humid_range = max(biome.humid_max - biome.humid_min, 0.01);
            float elev_range = max(biome.elev_max - biome.elev_min, 1.0);

            float temp_outside = max(
                max(biome.temp_min - habitat_temp, habitat_temp - biome.temp_max),
                0.0
            );
            float humid_outside = max(
                max(biome.humid_min - fallback_humid, fallback_humid - biome.humid_max),
                0.0
            );
            float elev_outside = max(
                max(biome.elev_min - elevation, elevation - biome.elev_max),
                0.0
            );

            // Échelles correspondant à une différence climatique ou
            // topographique significative. Un très léger terme de centre ne
            // sert qu'à départager deux intervalles équidistants.
            float boundary_dist = (
                temp_outside / 18.0
                + humid_outside / 0.18
                + elev_outside / 2500.0
            );
            float center_tiebreak = (
                abs(habitat_temp - temp_center) / temp_range
                + abs(fallback_humid - humid_center) / humid_range
                + abs(elevation - elev_center) / elev_range
            ) * 0.01;
            float dist = boundary_dist + center_tiebreak;
            
            if (dist < best_fallback_dist) {
                best_fallback_dist = dist;
                fallback_id = i;
            }
        }
        }
        best_id = fallback_id;
    }
    
    // === ÉCRITURE DES RÉSULTATS ===
    imageStore(biome_id, pixel, uvec4(best_id, 0u, 0u, 0u));
    imageStore(biome_habitat, pixel, vec4(habitat_temp, habitat_humid, float(habitat_flags), 0.0));
}
