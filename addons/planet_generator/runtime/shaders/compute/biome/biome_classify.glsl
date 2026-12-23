#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// BIOME CLASSIFICATION SHADER
// ============================================================================
// Classifie chaque pixel en biome sur des valeurs climatiques réelles (L10) :
// - Température annuelle (climate_texture.R) en °C
// - Précipitation annuelle P (climate_physics.R, mm/an) ; les plages du LUT
//   sont exprimées dans l'indice I = P / (P + 1000 mm) (diagramme de Whittaker)
// - Saisons (climate_physics.G = demi-amplitude A) : contraintes de
//   Köppen-Geiger portées par biome.climate_flags (limite des arbres Tw >= 10,
//   calotte Tw < 0, toundra, aridité P < 20 T + 280, climats tropicaux Tc >= 18)
// - Débit des rivières (river_flux) : ripisylves et plaines inondables
// - Élévation (geo_texture.R) en mètres
// - Masque eau (water_mask)
// - Type de planète (atmosphere_type)
//
// EXCLUT explicitement : rivières, calottes glaciaires, régions
// Utilise des tables Whittaker différentes par type de planète
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === SET 0 : TEXTURES D'ENTRÉE ===
layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;       // R=height, G=bedrock, B=sediment, A=water_height
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D climate_texture;   // R=temperature, G=humidity, B=windX, A=windY
layout(set = 0, binding = 2, r8ui) uniform readonly uimage2D water_mask;          // 0=terre, 1=eau salée, 2=eau douce
layout(set = 0, binding = 3, r32f) uniform readonly image2D river_flux;           // Débit (ripisylves, zones humides)

// === SET 0 : TEXTURES DE SORTIE ===
layout(set = 0, binding = 4, r32ui) uniform writeonly uimage2D biome_id;          // ID du biome
layout(set = 0, binding = 5, rgba8) uniform writeonly image2D biome_colored;      // Couleur RGBA8
layout(set = 0, binding = 6, rgba32f) uniform readonly image2D climate_physics;   // R=P mm/an, G=demi-amplitude °C

// === SET 1 : PARAMÈTRES ===
layout(push_constant, std430) uniform BiomeParams {
    uint width;
    uint height;
    uint atmosphere_type;    // 0=Terran, 1=Toxic, 2=Volcanic, 3=NoAtmo, 4=Dead, 5=Sterile
    uint seed;
    float sea_level;
    float cylinder_radius;
    float flux_humidity_boost;  // Réservé ABI : le biome reste indépendant des rivières
    float river_affluent_threshold; // Débit d'un affluent (seuil de ripisylve)
    float radius_km;                // Rayon physique (distances en km)
    float river_riviere_threshold;  // Débit d'une rivière (réservé)
    float river_fleuve_threshold;   // Débit d'un fleuve : ripisylve, plaine inondable
    float pad_c;
};

// === SET 2 : SSBO BIOMES DATA ===
// Structure alignée std430 (64 bytes par biome)
struct BiomeData {
    vec4 color;              // RGB + alpha (couleur du biome) - 16 bytes
    float temp_min;          // Température minimale (°C) - 4 bytes
    float temp_max;          // Température maximale (°C) - 4 bytes
    float humid_min;         // Humidité minimale (0-1) - 4 bytes
    float humid_max;         // Humidité maximale (0-1) - 4 bytes
    float elev_min;          // Élévation minimale (m) - 4 bytes
    float elev_max;          // Élévation maximale (m) - 4 bytes
    uint water_need;         // 0=pas d'eau, 1=eau salée, 2=eau douce - 4 bytes
    uint planet_type_mask;   // Bitmask des types de planètes valides - 4 bytes
    uint is_freshwater_only; // 1 si biome eau douce uniquement - 4 bytes
    uint is_saltwater_only;  // 1 si biome eau salée uniquement - 4 bytes
    uint climate_flags;      // Contraintes Köppen (PGPlanetData.CLIMATE_FLAG_*) - 4 bytes
    uint padding2;           // Alignement - 4 bytes
    // Total: 64 bytes
};

layout(set = 2, binding = 0, std430) readonly buffer BiomeLUT {
    uint biome_count;
    uint padding1;
    uint padding2;
    uint padding3;
    BiomeData biomes[];
};

// === CONSTANTES ===
const uint TYPE_TERRAN = 0u;
const uint TYPE_TOXIC = 1u;
const uint TYPE_VOLCANIC = 2u;
const uint TYPE_NO_ATMOS = 3u;
const uint TYPE_DEAD = 4u;
const uint TYPE_STERILE = 5u;
const uint TYPE_GAZEUZE = 6u;

// Types de planètes sans eau liquide
// Sans atmosphère = pas de pression pour maintenir l'eau liquide
// Stérile = planète rocheuse morte, pas d'eau
// Gazeuse = pas de surface solide
bool is_waterless_planet_type(uint ptype) {
    return (ptype == TYPE_NO_ATMOS) || (ptype == TYPE_STERILE) || (ptype == TYPE_GAZEUZE);
}

// Types de planètes sans atmosphère (affecte l'humidité)
bool is_airless_planet_type(uint ptype) {
    return (ptype == TYPE_NO_ATMOS) || (ptype == TYPE_STERILE) || (ptype == TYPE_GAZEUZE);
}

const float ALTITUDE_MAX = 25000.0;

const uint FLAG_TREES = 1u;
const uint FLAG_ICE = 2u;
const uint FLAG_TUNDRA = 4u;
const uint FLAG_ARID = 8u;
const uint FLAG_HYPERARID = 16u;
const uint FLAG_TROPICAL = 32u;
const uint FLAG_RIPARIAN = 64u;
const uint FLAG_WETLAND = 128u;
const uint FLAG_NOT_ICE = 256u;
const uint FLAG_MEDITERRANEAN = 512u;
const uint FLAG_OASIS = 1024u;
// Une oasis est un point d'eau : au-delà de cette largeur (km), c'est un lac.
const float OASIS_MAX_WIDTH_KM = 6.0;

// Contexte climatique saisonnier du pixel (rempli dans main).
struct ClimateContext {
    float warm_month;     // °C
    float cold_month;     // °C
    float precipitation;  // mm/an
    float aridity_limit;  // mm/an (Köppen : 20 T + 280)
    bool riparian;
    bool wetland;
    bool small_pond;      // eau douce de moins de OASIS_MAX_WIDTH_KM
    bool use_seasons;     // false sans atmosphère ou hors type terrestre
    float ascent;         // cm/s, < 0 sous la subsidence subtropicale
    float westerly;       // composante est du vent de surface (m/s)
    float amplitude;      // demi-amplitude saisonnière (°C)
};

// Retourne false si le biome viole une contrainte saisonnière de Köppen.
bool climate_flags_allow(uint flags, ClimateContext ctx) {
    if (flags == 0u || !ctx.use_seasons) {
        return (flags & (FLAG_RIPARIAN | FLAG_WETLAND)) == 0u || ctx.use_seasons;
    }
    if ((flags & FLAG_RIPARIAN) != 0u && !ctx.riparian) return false;
    if ((flags & FLAG_WETLAND) != 0u && !ctx.wetland) return false;
    if ((flags & FLAG_TREES) != 0u
        && (ctx.warm_month < 10.0 || ctx.precipitation < ctx.aridity_limit)) return false;
    if ((flags & FLAG_ICE) != 0u && ctx.warm_month >= 0.0) return false;
    if ((flags & FLAG_NOT_ICE) != 0u && ctx.warm_month < 0.0) return false;
    if ((flags & FLAG_TUNDRA) != 0u
        && (ctx.warm_month < 0.0 || ctx.warm_month >= 10.0)) return false;
    if ((flags & FLAG_ARID) != 0u && ctx.precipitation >= ctx.aridity_limit) return false;
    if ((flags & FLAG_HYPERARID) != 0u && ctx.precipitation >= ctx.aridity_limit * 0.5) return false;
    if ((flags & FLAG_TROPICAL) != 0u && ctx.cold_month < 18.0) return false;
    if ((flags & FLAG_OASIS) != 0u
        && (!ctx.small_pond || ctx.warm_month < 18.0)) return false;
    // Climat méditerranéen (Cs) : bord polaire de la subsidence subtropicale,
    // hivers doux. Faute de saisonnalité des pluies, la subsidence annuelle
    // sert d'indicateur de l'été sec.
    // Il se limite au flanc polaire (vents d'ouest déjà établis) et aux
    // régions sous influence maritime (côtes ouest, 30-45° sur Terre).
    if ((flags & FLAG_MEDITERRANEAN) != 0u
        && (ctx.ascent > -0.05 || ctx.westerly < 0.5 || ctx.amplitude > 11.0
            || ctx.cold_month < -3.0)) return false;
    return true;
}

// === FONCTIONS UTILITAIRES ===

// Générateur pseudo-aléatoire simple
float hash(vec2 p) {
    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
}

// Bruit Simplex 2D pour irrégularité naturelle des frontières
vec3 mod289(vec3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
vec2 mod289(vec2 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
vec3 permute(vec3 x) { return mod289(((x*34.0)+1.0)*x); }

float snoise(vec2 v) {
    const vec4 C = vec4(0.211324865405187, 0.366025403784439, -0.577350269189626, 0.024390243902439);
    vec2 i = floor(v + dot(v, C.yy));
    vec2 x0 = v - i + dot(i, C.xx);
    vec2 i1 = (x0.x > x0.y) ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
    vec4 x12 = x0.xyxy + C.xxzz;
    x12.xy -= i1;
    i = mod289(i);
    vec3 p = permute(permute(i.y + vec3(0.0, i1.y, 1.0)) + i.x + vec3(0.0, i1.x, 1.0));
    vec3 m = max(0.5 - vec3(dot(x0,x0), dot(x12.xy,x12.xy), dot(x12.zw,x12.zw)), 0.0);
    m = m*m; m = m*m;
    vec3 x = 2.0 * fract(p * C.www) - 1.0;
    vec3 h = abs(x) - 0.5;
    vec3 ox = floor(x + 0.5);
    vec3 a0 = x - ox;
    m *= 1.79284291400159 - 0.85373472095314 * (a0*a0 + h*h);
    vec3 g;
    g.x = a0.x * x0.x + h.x * x0.y;
    g.yz = a0.yz * x12.xz + h.yz * x12.yw;
    return 130.0 * dot(m, g);
}

// Bruit sur la sphère unité par projection triplanaire : chaque plan est
// pondéré par le carré de la composante normale correspondante. Le champ est
// continu à la couture de carte et garde la même taille géographique jusqu'aux
// pôles (l'ancienne projection (cos(lon), latitude) s'étirait en est-ouest).
float periodicClimateNoise(vec3 unit_point, float scale, vec2 offset) {
    vec3 w = unit_point * unit_point;
    float a = snoise(unit_point.xy * scale + offset);
    float b = snoise(unit_point.yz * scale + vec2(offset.y + 17.3, offset.x - 9.7));
    float c = snoise(unit_point.zx * scale + offset + vec2(-41.1, 23.9));
    // Normalisation : même amplitude que l'ancienne moyenne de deux bruits.
    return (a * w.z + b * w.x + c * w.y) * 0.70710678 / sqrt(max(dot(w, w), 1e-6));
}

// Calcule un score de correspondance pour un biome donné
// Retourne 0.0 si incompatible, > 0 si compatible (plus haut = meilleur match)
float compute_biome_score(
    BiomeData biome,
    float temperature,
    float humidity,
    float elevation,
    bool is_water,
    bool is_freshwater,
    bool is_saltwater,
    uint planet_type,
    ClimateContext climate_ctx
) {
    // Vérifier le type de planète (bitmask)
    uint planet_bit = 1u << planet_type;
    if ((biome.planet_type_mask & planet_bit) == 0u) {
        return 0.0;
    }
    if (!climate_flags_allow(biome.climate_flags, climate_ctx)) {
        return 0.0;
    }
    // Ripisylves et plaines inondables : milieux azonaux qui priment sur le
    // biome zonal dès que le réseau fluvial les justifie.
    if ((biome.climate_flags & (FLAG_RIPARIAN | FLAG_WETLAND)) != 0u && !is_water) {
        if (temperature < biome.temp_min || temperature > biome.temp_max
            || elevation < biome.elev_min || elevation > biome.elev_max) {
            return 0.0;
        }
        return (biome.climate_flags & FLAG_WETLAND) != 0u ? 60.0 : 50.0;
    }
    
    // === GESTION EAU DOUCE / EAU SALÉE ===
    // water_need: 0=pas d'eau, 1=eau salée préférée, 2=eau douce préférée
    bool biome_needs_water = (biome.water_need > 0u);
    bool biome_prefers_freshwater = (biome.is_freshwater_only == 1u);
    bool biome_prefers_saltwater = (biome.is_saltwater_only == 1u);
    
    // Si le biome nécessite de l'eau mais le pixel n'en a pas
    if (biome_needs_water && !is_water) {
        return 0.0;
    }
    
    // ⚠️ CORRECTION CRITIQUE : Si le biome NE nécessite PAS d'eau mais que le pixel EN a
    // Les biomes terrestres (désert, forêt, etc.) ne doivent JAMAIS être placés sur l'eau
    if (!biome_needs_water && is_water) {
        return 0.0;
    }
    
    // LOGIQUE STRICTE : Un biome d'eau DOIT correspondre au type d'eau du pixel
    if (biome_needs_water && is_water) {
        // Si le biome est marqué eau douce uniquement
        if (biome_prefers_freshwater) {
            // Le pixel DOIT être eau douce
            if (!is_freshwater) {
                return 0.0;  // Pixel eau salée sur biome eau douce → REJET
            }
        }
        // Si le biome est marqué eau salée uniquement
        else if (biome_prefers_saltwater) {
            // Le pixel DOIT être eau salée
            if (is_freshwater) {
                return 0.0;  // Pixel eau douce sur biome eau salée → REJET
            }
        }
        // Si le biome n'a ni flag freshwater ni saltwater
        // C'est un biome "générique" qui accepte les deux types d'eau
        // (cas rare, normalement tous les biomes d'eau devraient avoir un flag)
    }
    
    // Vérifier si le pixel est dans les plages acceptables
    // Température
    if (temperature < biome.temp_min || temperature > biome.temp_max) {
        return 0.0;
    }
    
    // Humidité
    if (humidity < biome.humid_min || humidity > biome.humid_max) {
        return 0.0;
    }
    
    // Élévation
    if (elevation < biome.elev_min || elevation > biome.elev_max) {
        return 0.0;
    }
    
    // Calculer un score basé sur la proximité du centre des plages
    float temp_center = (biome.temp_min + biome.temp_max) * 0.5;
    float humid_center = (biome.humid_min + biome.humid_max) * 0.5;
    float elev_center = (biome.elev_min + biome.elev_max) * 0.5;
    
    float temp_range = max(biome.temp_max - biome.temp_min, 1.0);
    float humid_range = max(biome.humid_max - biome.humid_min, 0.01);
    float elev_range = max(biome.elev_max - biome.elev_min, 1.0);
    
    // Distance normalisée au centre (0 = parfait, 1 = aux bords)
    float temp_dist = abs(temperature - temp_center) / (temp_range * 0.5);
    float humid_dist = abs(humidity - humid_center) / (humid_range * 0.5);
    float elev_dist = abs(elevation - elev_center) / (elev_range * 0.5);
    
    // Score inversé (plus proche du centre = meilleur score)
    float score = 3.0 - (temp_dist + humid_dist + elev_dist);
    
    // Bonus pour correspondance exacte du type d'eau
    if (biome_needs_water && is_water) {
        score += 0.5;
        // Bonus supplémentaire si le type d'eau correspond exactement
        if (biome_prefers_freshwater && is_freshwater) {
            score += 1.0;  // Gros bonus pour eau douce sur biome eau douce
        } else if (biome_prefers_saltwater && is_saltwater) {
            score += 1.0;  // Gros bonus pour eau salée sur biome eau salée
        }
    }
    
    // SPÉCIFICITÉ MULTIPLICATIVE : favorise les biomes aux plages étroites
    // sans écraser les biomes généralistes à 0.001
    // Chaque facteur tend vers 1.0 pour les plages étroites et vers 0 pour
    // les plages très larges, mais le produit ne tombe jamais à zéro.
    float specificity = 1.0;
    specificity *= 15.0 / (15.0 + temp_range);       // 200° → 0.07, 30° → 0.33, 5° → 0.75
    specificity *= 1.5 / (1.5 + humid_range * 5.0);  // 1.0 → 0.23, 0.3 → 0.56, 0.1 → 0.75
    specificity *= 8000.0 / (8000.0 + elev_range);    // 50000 → 0.14, 1000 → 0.89, 50 → 0.99
    
    score *= specificity;
    
    return max(score, 0.001);  // Toujours > 0 si on arrive ici
}

// === MAIN ===
void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    
    // Vérification des limites
    if (pixel.x >= int(width) || pixel.y >= int(height)) {
        return;
    }
    
    // === LECTURE DES DONNÉES D'ENTRÉE ===
    vec4 geo = imageLoad(geo_texture, pixel);
    vec4 climate = imageLoad(climate_texture, pixel);
    uint water_type = imageLoad(water_mask, pixel).r;
    
    float elevation = geo.r;           // Hauteur en mètres
    float water_height = geo.a;        // Colonne d'eau
    float temperature = climate.r;     // Température en °C
    float humidity = climate.g;        // Humidité 0-1
    
    // === GESTION DES TYPES DE PLANÈTES SPÉCIAUX ===
    // Planètes gazeuses et sans atmosphère : pas d'eau liquide
    bool waterless_planet = is_waterless_planet_type(atmosphere_type);
    bool airless_planet = is_airless_planet_type(atmosphere_type);
    
    // Pour les planètes sans eau, forcer water_type à 0
    if (waterless_planet) {
        water_type = 0u;
        water_height = 0.0;
    }
    
    // Pour les planètes sans atmosphère, l'humidité n'a pas de sens
    if (airless_planet) {
        humidity = 0.0;
    }
    
    // Le réseau fluvial est une couche hydrologique superposée. Il ne modifie
    // jamais la classe du biome sous-jacent : les ripisylves et couleurs de
    // rivière sont rendues plus tard via river_biome_id dans final_map.glsl.
    
    // Déterminer le type d'eau UNIQUEMENT depuis water_mask
    // water_mask est la source de vérité après HydrologySolver:
    // - 0 = terre
    // - 1 = eau salée
    // - 2 = eau douce
    // NOTE: On NE se fie plus à water_height car water_mask est maintenant correct
    bool is_water = (water_type > 0u);
    bool is_freshwater = (water_type == 2u);
    bool is_saltwater = (water_type == 1u);
    bool is_underwater = (elevation < sea_level && is_water);
    
    // Forcer pas d'eau si planète sans eau
    if (waterless_planet) {
        is_water = false;
        is_freshwater = false;
        is_saltwater = false;
    }
    
    // Ajuster l'élévation pour les zones sous-marines (profondeur)
    float effective_elevation = elevation;
    if (is_underwater) {
        effective_elevation = elevation;  // Garder la profondeur réelle
    }
    
    // Microclimats multi-échelles, exprimés sur la sphère unité plutôt
    // qu'en pixels. Les détails gardent ainsi la même taille géographique à
    // 512 px ou 4K, et de l'équateur aux pôles.
    vec3 unit_point = pg_noise_rotate(pg_cell_unit_vector(pixel, width, height));
    vec2 seed_offset = vec2(float(seed % 4093u) * 0.071, float(seed % 6151u) * 0.053);
    float broad_microclimate = periodicClimateNoise(
        unit_point, 2.8, seed_offset
    );
    float regional_microclimate = periodicClimateNoise(
        unit_point, 7.2, seed_offset + vec2(31.7, -18.2)
    );
    float local_microclimate = periodicClimateNoise(
        unit_point, 16.5, seed_offset + vec2(-63.1, 44.8)
    );
    float boundary_detail = periodicClimateNoise(
        unit_point, 31.0, seed_offset + vec2(91.4, 12.6)
    );
    float microclimate = broad_microclimate * 0.48
        + regional_microclimate * 0.30
        + local_microclimate * 0.16
        + boundary_detail * 0.06;
    // Le climat physique porte déjà la variabilité régionale : le bruit ne
    // fait plus que découper finement les écotones (±1 °C environ).
    float temp_with_noise = temperature + microclimate * 1.0;
    
    // Pour les planètes sans atmosphère, pas de bruit d'humidité
    float humid_with_noise = humidity;
    if (!airless_planet) {
        float humid_broad = periodicClimateNoise(
            unit_point, 4.6,
            seed_offset + vec2(-47.0, 83.0)
        );
        float humid_regional = periodicClimateNoise(
            unit_point, 12.8,
            seed_offset + vec2(72.5, -36.2)
        );
        float humid_detail = periodicClimateNoise(
            unit_point, 27.0,
            seed_offset + vec2(-11.3, 119.7)
        );
        float humid_noise = (
            humid_broad * 0.56 + humid_regional * 0.31 + humid_detail * 0.13
        ) * 0.03;
        humid_with_noise = clamp(humidity + humid_noise, 0.0, 1.0);
    }
    
    // === CONTEXTE SAISONNIER (KÖPPEN) ===
    vec4 physics = imageLoad(climate_physics, pixel);
    ClimateContext climate_ctx;
    climate_ctx.use_seasons = (atmosphere_type == TYPE_TERRAN);
    climate_ctx.warm_month = temp_with_noise + physics.g;
    climate_ctx.cold_month = temp_with_noise - physics.g;
    // Précipitation déduite de l'indice bruité, pour rester cohérente avec
    // la recherche dans le LUT.
    float h_clamped = clamp(humid_with_noise, 0.0, 0.995);
    climate_ctx.precipitation = 1000.0 * h_clamped / (1.0 - h_clamped);
    climate_ctx.aridity_limit = max(20.0 * temp_with_noise + 280.0, 0.0);
    climate_ctx.riparian = false;
    climate_ctx.wetland = false;
    climate_ctx.small_pond = false;
    if (climate_ctx.use_seasons && is_freshwater) {
        // Petit point d'eau : aucune autre eau sur trois anneaux de seize
        // directions, le premier à OASIS_MAX_WIDTH_KM. Les anneaux suivants
        // écartent les bras étroits des grands lacs.
        vec2 pond_cell_km = pg_cell_size_km(pixel, width, height, radius_km);
        climate_ctx.small_pond = true;
        for (int k = 0; k < 48 && climate_ctx.small_pond; k++) {
            float angle = float(k) * 0.39269908;
            float distance_km = OASIS_MAX_WIDTH_KM * (1.0 + 0.5 * float(k / 16));
            ivec2 offset = ivec2(round(vec2(cos(angle), sin(angle)) * distance_km
                / max(pond_cell_km, vec2(0.05))));
            climate_ctx.small_pond =
                imageLoad(water_mask, pg_wrap_cell(pixel + offset, width, height)).r == 0u;
        }
    }
    climate_ctx.ascent = physics.a;
    climate_ctx.westerly = climate.b;
    climate_ctx.amplitude = physics.g;
    if (climate_ctx.use_seasons && !is_water && climate_ctx.warm_month >= 5.0
        && river_fleuve_threshold > 0.0 && river_fleuve_threshold < 1.0e19) {
        // Débit maximal dans un rayon d'environ 1 km (ripisylve) et pente
        // locale (plaine d'inondation), en distances physiques.
        vec2 cell_km = pg_cell_size_km(pixel, width, height, radius_km);
        int rx = clamp(int(round(1.0 / max(cell_km.x, 0.05))), 1, 3);
        int ry = clamp(int(round(1.0 / max(cell_km.y, 0.05))), 1, 3);
        float max_flux = 0.0;
        for (int dy = -ry; dy <= ry; dy++) {
            for (int dx = -rx; dx <= rx; dx++) {
                ivec2 q = pg_wrap_cell(pixel + ivec2(dx, dy), width, height);
                if (imageLoad(water_mask, q).r == 0u || (dx == 0 && dy == 0)) {
                    max_flux = max(max_flux, imageLoad(river_flux, q).r);
                }
            }
        }
        float hx = imageLoad(geo_texture, pg_wrap_cell(pixel + ivec2(1, 0), width, height)).r
            - imageLoad(geo_texture, pg_wrap_cell(pixel - ivec2(1, 0), width, height)).r;
        float hy = imageLoad(geo_texture, pg_wrap_cell(pixel + ivec2(0, 1), width, height)).r
            - imageLoad(geo_texture, pg_wrap_cell(pixel - ivec2(0, 1), width, height)).r;
        float slope = length(vec2(hx / (2.0 * cell_km.x), hy / (2.0 * cell_km.y))) / 1000.0; // m/m
        // Forêt-galerie le long des fleuves (≈ 4 % des terres émergées à
        // 752×376) ; les petits cours d'eau ne changent pas le biome.
        climate_ctx.riparian = max_flux >= river_fleuve_threshold;
        // Grand fleuve en plaine quasi plane (pente < 6 m/km) : plaine inondable.
        climate_ctx.wetland = max_flux >= river_fleuve_threshold * 2.0 && slope < 0.006;
    }

    // === RECHERCHE DES MEILLEURS BIOMES (TOP N CANDIDATS) ===
    // Conserver quelques candidats permet de modeler les écotones, mais le
    // classement physique reste prioritaire.
    const uint NO_BIOME_FOUND = 0xFFFFFFFFu;
    const vec4 ERROR_COLOR = vec4(1.0, 0.0, 0.0, 1.0);  // ROUGE = erreur/pas de biome
    const int MAX_CANDIDATES = 5;
    
    // Tableau de candidats (triés par score décroissant)
    uint candidate_ids[5];
    float candidate_scores[5];
    vec4 candidate_colors[5];
    int num_candidates = 0;
    
    for (uint i = 0u; i < biome_count; i++) {
        BiomeData biome = biomes[i];
        
        float score = compute_biome_score(
            biome,
            temp_with_noise,
            humid_with_noise,
            effective_elevation,
            is_water,
            is_freshwater,
            is_saltwater,
            atmosphere_type,
            climate_ctx
        );
        
        if (score > 0.0) {
            // Insertion triée dans le tableau de candidats (top N)
            int insert_pos = num_candidates;
            for (int j = 0; j < num_candidates; j++) {
                if (score > candidate_scores[j]) {
                    insert_pos = j;
                    break;
                }
            }
            
            // Décaler les éléments pour faire de la place
            int limit = min(num_candidates, MAX_CANDIDATES - 1);
            for (int j = limit; j > insert_pos; j--) {
                candidate_ids[j] = candidate_ids[j - 1];
                candidate_scores[j] = candidate_scores[j - 1];
                candidate_colors[j] = candidate_colors[j - 1];
            }
            
            // Insérer le nouveau candidat
            if (insert_pos < MAX_CANDIDATES) {
                candidate_ids[insert_pos] = i;
                candidate_scores[insert_pos] = score;
                candidate_colors[insert_pos] = biome.color;
                num_candidates = min(num_candidates + 1, MAX_CANDIDATES);
            }
        }
    }
    
    // === FALLBACK : Si aucun candidat exact, chercher le biome le plus proche ===
    if (num_candidates == 0) {
        // Recherche relaxée : ignorer les plages strictes, trouver le biome
        // le plus proche par distance normalisée (température + humidité + élévation)
        float best_fallback_dist = 1e20;
        uint fallback_id = 0u;
        vec4 fallback_color = vec4(0.5, 0.5, 0.5, 1.0);  // Gris par défaut si vraiment rien
        
        for (int strict_pass = 1; strict_pass >= 0 && best_fallback_dist >= 1e19; strict_pass--) {
        for (uint i = 0u; i < biome_count; i++) {
            BiomeData biome = biomes[i];
            
            // Filtrer par type de planète (obligatoire)
            uint planet_bit = 1u << atmosphere_type;
            if ((biome.planet_type_mask & planet_bit) == 0u) continue;
            
            // Les milieux azonaux ne servent jamais de repli.
            if ((biome.climate_flags & (FLAG_RIPARIAN | FLAG_WETLAND)) != 0u) continue;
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
            // tropical sans candidat exact pouvait ainsi devenir polaire.
            float temp_center = (biome.temp_min + biome.temp_max) * 0.5;
            float humid_center = (biome.humid_min + biome.humid_max) * 0.5;
            float elev_center = (biome.elev_min + biome.elev_max) * 0.5;

            float temp_range = max(biome.temp_max - biome.temp_min, 1.0);
            float humid_range = max(biome.humid_max - biome.humid_min, 0.01);
            float elev_range = max(biome.elev_max - biome.elev_min, 1.0);

            float temp_outside = max(
                max(biome.temp_min - temp_with_noise, temp_with_noise - biome.temp_max),
                0.0
            );
            float humid_outside = max(
                max(biome.humid_min - humid_with_noise, humid_with_noise - biome.humid_max),
                0.0
            );
            float elev_outside = max(
                max(biome.elev_min - effective_elevation, effective_elevation - biome.elev_max),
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
                abs(temp_with_noise - temp_center) / temp_range
                + abs(humid_with_noise - humid_center) / humid_range
                + abs(effective_elevation - elev_center) / elev_range
            ) * 0.01;
            float dist = boundary_dist + center_tiebreak;
            
            if (dist < best_fallback_dist) {
                best_fallback_dist = dist;
                fallback_id = i;
                fallback_color = biome.color;
            }
        }
        }
        
        // Utiliser le fallback comme unique candidat
        candidate_ids[0] = fallback_id;
        candidate_scores[0] = 0.001;
        candidate_colors[0] = fallback_color;
        num_candidates = 1;
    }
    
    // === SÉLECTION PARMI LES CANDIDATS ===
    uint best_biome_id = NO_BIOME_FOUND;
    vec4 best_color = ERROR_COLOR;
    
    if (num_candidates == 1) {
        // Un seul candidat, pas de choix à faire
        best_biome_id = candidate_ids[0];
        best_color = candidate_colors[0];
    }
    else {
        // Le meilleur score physique reste la décision principale. L'ancien
        // tirage pondéré pouvait choisir le cinquième biome compatible au cœur
        // d'une région et produisait une mosaïque arbitraire. Un champ cohérent
        // ne départage désormais que les deux candidats réellement proches :
        // il déforme les écotones sans repeindre l'intérieur des biomes.
        float top_score = max(candidate_scores[0], 0.001);
        float second_score = max(candidate_scores[1], 0.0);
        float ambiguity = 1.0 - clamp(
            (top_score - second_score) / top_score,
            0.0,
            1.0
        );
        int viable_count = 1;
        for (int j = 1; j < num_candidates; j++) {
            if (candidate_scores[j] >= top_score * 0.72) {
                viable_count = j + 1;
            }
        }

        int selected = 0;
        float selected_score = -1e20;
        for (int j = 0; j < viable_count; j++) {
            float candidate_phase = float(candidate_ids[j]) * 13.731;
            vec2 candidate_offset = seed_offset + vec2(
                candidate_phase,
                -candidate_phase * 0.617
            );
            float territory = periodicClimateNoise(
                unit_point, 4.1,
                candidate_offset
            ) * 0.64;
            territory += periodicClimateNoise(
                unit_point, 13.5,
                candidate_offset + vec2(39.2, -71.4)
            ) * 0.27;
            territory += periodicClimateNoise(
                unit_point, 29.0,
                candidate_offset + vec2(-84.6, 25.1)
            ) * 0.09;
            float adjusted_score = candidate_scores[j]
                + territory * top_score * 0.16 * ambiguity;
            if (adjusted_score > selected_score) {
                selected_score = adjusted_score;
                selected = j;
            }
        }

        best_biome_id = candidate_ids[selected];
        best_color = candidate_colors[selected];
    }
    
    // === ÉCRITURE DES RÉSULTATS ===
    imageStore(biome_id, pixel, uvec4(best_biome_id, 0u, 0u, 0u));
    imageStore(biome_colored, pixel, best_color);
}
