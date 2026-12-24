#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/dry_geology.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/surface_lighting.glslinc"

// ============================================================================
// FINAL MAP SHADER - Combinaison des couches visuelles
// ============================================================================
// Ce shader génère la carte finale en combinant plusieurs couches :
// 1. geo_texture : palette hypsométrique et ombrage topographique
// 2. biome_id : modulation écologique de la palette cartographique
// 3. river_flux : cours d'eau principaux
// 4. ice_caps : banquise maritime en overlay prioritaire
// 5. climat + relief : neige et givre terrestres calculés localement
//
// Le résultat n'est volontairement ni une copie de biome_colored, ni une
// simple texture de végétation : c'est une carte physique stylisée.
//
// Entrées :
// - biome_id (R32UI) : Index du biome pour lookup SSBO
// - biome_colored (RGBA8) : Couleur distinctive des biomes (modulation)
// - river_flux (R32F) : Intensité du flux des rivières
// - geo_texture (RGBA32F) : R=height pour calcul ombrage
// - climate_texture (RGBA32F) : R=température, G=humidité continues
// - ice_caps (RGBA8) : Banquise uniquement (couleur, alpha=concentration)
// - BiomeLUT (SSBO) : Couleurs végétation des biomes
//
// Sorties :
// - final_map (RGBA8) : Carte physique stylisée, directement utilisable
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === SET 0: TEXTURES ===
layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba8) uniform readonly image2D biome_colored;
layout(set = 0, binding = 2, r32f) uniform readonly image2D river_flux;
layout(set = 0, binding = 3, rgba8) uniform readonly image2D ice_caps;
layout(set = 0, binding = 4, rgba8) uniform readonly image2D water_colored;
layout(set = 0, binding = 5, rgba8) uniform writeonly image2D final_map;
layout(set = 0, binding = 6, r32ui) uniform readonly uimage2D biome_id;
layout(set = 0, binding = 7, r32ui) uniform readonly uimage2D river_biome_id;
layout(set = 0, binding = 8, rgba32f) uniform readonly image2D climate_texture;

// === PARAMETERS (push constant, 48 octets) ===
layout(push_constant, std430) uniform FinalMapParams {
    uint width;
    uint height;
    uint atmosphere_type;
    float river_threshold;      // Seuil de flux pour afficher une rivière (défaut: 5.0)
    float relief_strength;      // Force de l'ombrage topographique (défaut: 0.3)
    float sea_level;
    float min_elevation;        // Élévation minimale pour normalisation
    float max_elevation;        // Élévation maximale pour normalisation
    float water_relief_factor;  // Facteur de réduction du relief sur l'eau (défaut: 0.2)
    float planet_radius_km;     // Rayon réel (km) ; 0 = déduit de la grille (cellules de 1 km²)
    uint render_seed;           // Graine du bruit d'écotones (reproductible)
    float pad_c;                // Bourrage : le bloc push_constant fait 48 octets
} params;

// === SET 2: BIOMES SSBO (VEGETATION COLORS) ===
// Structure alignée std430 (64 bytes par biome) - doit correspondre à biome_classify.glsl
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
    uint padding1;           // Alignement - 4 bytes
    uint padding2;           // Alignement - 4 bytes
    // Total: 64 bytes
};

layout(set = 2, binding = 0, std430) readonly buffer BiomeLUT {
    uint biome_count;
    uint header_padding1;
    uint header_padding2;
    uint header_padding3;
    BiomeData biomes[];
};

// ============================================================================
// CRYOSPHERE FALLBACK COLOR BY ATMOSPHERE
// ============================================================================

const vec3 ICE_TERRAN = vec3(0.90, 0.94, 0.97);
const vec3 ICE_TOXIC = vec3(0.78, 0.86, 0.73);
const vec3 ICE_VOLCANIC = vec3(0.76, 0.77, 0.76);
const vec3 ICE_AIRLESS = vec3(0.76, 0.84, 0.88);
const vec3 ICE_DEAD = vec3(0.72, 0.75, 0.70);
const vec3 ICE_STERILE = vec3(0.82, 0.84, 0.83);

vec3 getCryosphereColor(uint atmo) {
    if (atmo == 1u) return ICE_TOXIC;
    if (atmo == 2u) return ICE_VOLCANIC;
    if (atmo == 3u) return ICE_AIRLESS;
    if (atmo == 4u) return ICE_DEAD;
    if (atmo == 5u) return ICE_STERILE;
    return ICE_TERRAN;
}

// ============================================================================
// FRESHWATER SOURCE COLOR - identique à hydrology_water_color.glsl
// ============================================================================

vec3 freshwaterSourceColor(uint atmo) {
    if (atmo == 1u) return vec3(99.0, 108.0, 58.0) / 255.0;
    if (atmo == 2u) return vec3(184.0, 73.0, 27.0) / 255.0;
    if (atmo == 4u) return vec3(76.0, 79.0, 66.0) / 255.0;
    return vec3(69.0, 132.0, 210.0) / 255.0;
}

// ============================================================================
// HILLSHADE CALCULATION
// ============================================================================

// imageLoad() does not apply sampler addressing. Keep every X coordinate
// explicitly inside the real storage image before hillshade/ecotone reads.
// Avoid a signed remainder with a negative left operand: the same class of
// edge access previously produced the precipitation seam on the first columns.
int wrapMapX(int x, int width) {
    int safe_width = max(width, 1);
    if (x < 0) {
        return safe_width - 1 - ((-x - 1) % safe_width);
    }
    return x % safe_width;
}

ivec2 wrappedPosition(ivec2 pos, int w, int h) {
    // All final-map input layers are allocated at the same resolution. Geo is
    // permanent and therefore the authoritative storage extent for wrapping.
    ivec2 map_size = imageSize(geo_texture);
    int map_width = max(map_size.x, 1);
    int map_height = max(map_size.y, 1);
    return ivec2(
        wrapMapX(pos.x, map_width),
        clamp(pos.y, 0, map_height - 1)
    );
}

float elevationAt(ivec2 pos, int w, int h) {
    return imageLoad(geo_texture, wrappedPosition(pos, w, h)).r;
}

// Filtre en croix très léger réservé au rendu. Il ne modifie jamais la donnée
// physique et évite que le bruit pixel par pixel transforme les isolignes en
// un maillage illisible.
float displayElevation(ivec2 pos, int w, int h) {
    float center = elevationAt(pos, w, h) * 4.0;
    center += elevationAt(pos + ivec2(-1, 0), w, h);
    center += elevationAt(pos + ivec2(1, 0), w, h);
    center += elevationAt(pos + ivec2(0, -1), w, h);
    center += elevationAt(pos + ivec2(0, 1), w, h);
    return center * 0.125;
}

// ---------------------------------------------------------------------------
// Grandeurs physiques du rendu (lot L13)
// ---------------------------------------------------------------------------
// Toutes les grandeurs du relief sont des pentes en m/m calculées avec la
// taille réelle de la cellule (pg_cell_size_m : plus étroite en est-ouest
// vers les pôles) et le rayon réel de la planète. Aucune n'est relative à la
// largeur de l'image : une grille grossière (pipeline tuilé, lot L8) donne la
// même lecture, avec des pentes simplement plus douces car moyennées sur des
// cellules plus grandes.

// Exagération verticale de l'ombrage (facteur z cartographique). À 1 km de
// résolution, les chaînes du lot L9 ont des pentes médianes de 8 à 11 % et les
// plaines de 1 à 2 % : un facteur 4, habituel pour un MNT kilométrique vu à
// l'échelle globale, rend les chaînes lisibles sans transformer les plaines
// en tôle ondulée.
const float RELIEF_VERTICAL_EXAGGERATION = 4.0;
// Distance de l'horizon examiné par l'occlusion ambiante (km).
const float AMBIENT_OCCLUSION_RADIUS_KM = 4.0;

float planetRadiusKm(int w, int h) {
    if (params.planet_radius_km > 0.0) {
        return params.planet_radius_km;
    }
    return pg_radius_km_from_grid(uint(w), uint(h), 1.0);
}

vec2 cellSizeM(ivec2 pos, int w, int h) {
    return pg_cell_size_m(pos, uint(w), uint(h), planetRadiusKm(w, h));
}

// Gradient de l'altitude affichée en m/m (x = vers l'est, y = vers le sud).
vec2 surfaceGradient(ivec2 pos, int w, int h) {
    vec2 cell_m = cellSizeM(pos, w, h);
    float h_left = displayElevation(pos + ivec2(-1, 0), w, h);
    float h_right = displayElevation(pos + ivec2(1, 0), w, h);
    float h_up = displayElevation(pos + ivec2(0, -1), w, h);
    float h_down = displayElevation(pos + ivec2(0, 1), w, h);
    return vec2(
        (h_right - h_left) / (2.0 * cell_m.x),
        (h_down - h_up) / (2.0 * cell_m.y)
    );
}

// Ombrage multidirectionnel (MDOW, Mark 1992) : quatre azimuts 225°, 270°,
// 315° et 360° pondérés selon l'exposition du versant, avec une préférence
// pour le soleil dominant PG_SUN_AZIMUTH_DEG (315°, surface_lighting.glslinc). Les versants parallèles à une source
// unique restent ainsi lisibles. Une surface plane vaut exactement 0.5.
float calculateTopoShading(ivec2 pos, int w, int h) {
    vec2 slope = surfaceGradient(pos, w, h) * RELIEF_VERTICAL_EXAGGERATION;
    vec3 normal = normalize(vec3(-slope.x, -slope.y, 1.0));
    const float SUN_ELEVATION = radians(PG_SUN_ELEVATION_DEG);
    float sun_z = sin(SUN_ELEVATION);
    float sun_h = cos(SUN_ELEVATION);
    float slope_len = length(slope);
    // Exposition du versant (direction de descente), dans le repère image.
    vec2 downhill = slope_len > 1e-6 ? -slope / slope_len : vec2(0.0, -1.0);

    const float AZIMUTHS[4] = float[4](225.0, 270.0, 315.0, 360.0);
    const float BIAS[4] = float[4](0.5, 0.8, 2.0, 0.8);
    float shade_sum = 0.0;
    float weight_sum = 0.0;
    for (int i = 0; i < 4; ++i) {
        vec2 lh = pg_light_horizontal(AZIMUTHS[i]);
        vec3 light_dir = vec3(lh * sun_h, sun_z);
        // sin² de l'angle entre l'exposition et l'azimut : une source rasante
        // par rapport au versant révèle le mieux sa forme.
        float c = dot(downhill, lh);
        float weight = (1.0 - c * c) * 0.75 + 0.25;
        weight *= BIAS[i];
        shade_sum += dot(normal, light_dir) * weight;
        weight_sum += weight;
    }
    float shade = shade_sum / max(weight_sum, 1e-6);
    return clamp(0.5 + (shade - sun_z) * 0.65, 0.0, 1.0);
}

// Occlusion ambiante légère : tangente moyenne de l'horizon dans huit
// directions à AMBIENT_OCCLUSION_RADIUS_KM. Les vallées encaissées et les
// fonds de cirque reçoivent moins de ciel que les crêtes. Renvoie un facteur
// de lumière dans [0.72, 1].
float ambientOcclusion(ivec2 pos, int w, int h) {
    vec2 cell_m = cellSizeM(pos, w, h);
    float radius_m = AMBIENT_OCCLUSION_RADIUS_KM * 1000.0;
    float center = displayElevation(pos, w, h);
    float occlusion = 0.0;
    for (int i = 0; i < 8; ++i) {
        float a = float(i) * (PG_TAU / 8.0);
        vec2 dir = vec2(cos(a), sin(a));
        vec2 offset_cells = dir * radius_m / cell_m;
        offset_cells.x = clamp(offset_cells.x, -float(w) * 0.25, float(w) * 0.25);
        ivec2 offset = ivec2(round(offset_cells));
        if (offset == ivec2(0)) {
            offset = ivec2(round(dir));
        }
        float dist_m = length(vec2(offset) * cell_m);
        float rise = displayElevation(pos + offset, w, h) - center;
        occlusion += max(rise, 0.0) / max(dist_m, 1.0);
    }
    occlusion /= 8.0;
    // tan(horizon) de 0.05 (vallée douce) à 0.35 (gorge profonde).
    return 1.0 - 0.28 * smoothstep(0.02, 0.35, occlusion);
}

// Détail haute fréquence dérivé du relief brut, exprimé comme une courbure
// (écart au voisinage, en m, rapporté à la distance des voisins en km). Les
// palettes rocheuses perdent facilement leurs petits cratères et coulées
// lorsqu'elles ne varient qu'avec de grands champs climatiques ; ce passe-haut
// restaure leur lecture sans ajouter de bruit arbitraire à la géographie.
float localTerrainDetail(ivec2 pos, int w, int h) {
    float center = elevationAt(pos, w, h);
    float cardinal = (
        elevationAt(pos + ivec2(-1, 0), w, h)
        + elevationAt(pos + ivec2(1, 0), w, h)
        + elevationAt(pos + ivec2(0, -1), w, h)
        + elevationAt(pos + ivec2(0, 1), w, h)
    ) * 0.25;
    float diagonal = (
        elevationAt(pos + ivec2(-1, -1), w, h)
        + elevationAt(pos + ivec2(1, -1), w, h)
        + elevationAt(pos + ivec2(-1, 1), w, h)
        + elevationAt(pos + ivec2(1, 1), w, h)
    ) * 0.25;
    float neighborhood = mix(cardinal, diagonal, 0.34);
    vec2 cell_km = cellSizeM(pos, w, h) * 0.001;
    float neighbor_km = max(0.5 * (cell_km.x + cell_km.y), 0.25);
    // 900 m d'écart pour un voisinage à 1 km = détail maximal.
    return clamp((center - neighborhood) / (900.0 * neighbor_km), -1.0, 1.0);
}

// Rugosité : pente moyenne (m/m) vers les quatre voisins. Calibrée sur le
// relief tectonique du lot L9 à 1 km : plaines ~0.01, collines ~0.03-0.08,
// chaînes de montagnes 0.1-0.3.
float terrainRuggedness(ivec2 pos, int w, int h) {
    vec2 cell_m = cellSizeM(pos, w, h);
    float center = elevationAt(pos, w, h);
    float slope = 0.0;
    slope += abs(elevationAt(pos + ivec2(-1, 0), w, h) - center) / cell_m.x;
    slope += abs(elevationAt(pos + ivec2(1, 0), w, h) - center) / cell_m.x;
    slope += abs(elevationAt(pos + ivec2(0, -1), w, h) - center) / cell_m.y;
    slope += abs(elevationAt(pos + ivec2(0, 1), w, h) - center) / cell_m.y;
    slope *= 0.25;
    return smoothstep(0.01, 0.20, slope);
}

// Tramage stable sous-pixel pour l'export RGBA8. Sans lui, les gradients très
// doux d'humidité se quantifient en isolignes parallèles visibles. L'amplitude
// reste proche d'un niveau 8 bits et ne modifie donc pas la palette perçue.
float landColorDither(ivec2 pos) {
    uint value = uint(pos.x) * 0x9E3779B9u ^ uint(pos.y) * 0x85EBCA6Bu;
    value ^= value >> 16;
    value *= 0x7FEB352Du;
    value ^= value >> 15;
    return (float(value & 1023u) / 1023.0 - 0.5) * (1.75 / 255.0);
}

// ============================================================================
// CONTEXTE DE SURFACE À PLEINE RÉSOLUTION (correctif « effet arcade »)
// ============================================================================
// Diagnostic du 2026-12-21 : 84 % de la couleur des terres venait de l'indice
// de pluie G, un champ lisse calculé sur une grille grossière, encore filtré
// ici sur ~9 cellules. Les isohyètes devenaient des taches rondes vert/sable.
// La couleur ne lit plus que la valeur locale de G, puis la module par ce que
// la carte connaît à 1 km : drainage (débit des rivières), indice topographique
// d'humidité, exposition des versants, et une hétérogénéité fractale des sols
// qui dentelle les écotones comme sur une image satellite. Ces modulations ne
// touchent que le rendu, jamais la donnée climatique.

// --- Bruit de gradient 3D sur la sphère (sans couture ni pôle étiré) ---------

uvec3 pgHash3(uvec3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    return v;
}

vec3 pgGradient(ivec3 cell, uint seed) {
    uvec3 h = pgHash3(uvec3(cell) ^ uvec3(seed, seed * 0x9E3779B9u, seed * 0x85EBCA6Bu));
    return vec3(h >> 8u) * (2.0 / 16777215.0) - 1.0;
}

// Bruit de gradient (Perlin) à interpolation quintique, valeurs ~[-1, 1].
float pgGradientNoise(vec3 p, uint seed) {
    ivec3 i = ivec3(floor(p));
    vec3 f = p - vec3(i);
    vec3 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float n000 = dot(pgGradient(i + ivec3(0, 0, 0), seed), f - vec3(0, 0, 0));
    float n100 = dot(pgGradient(i + ivec3(1, 0, 0), seed), f - vec3(1, 0, 0));
    float n010 = dot(pgGradient(i + ivec3(0, 1, 0), seed), f - vec3(0, 1, 0));
    float n110 = dot(pgGradient(i + ivec3(1, 1, 0), seed), f - vec3(1, 1, 0));
    float n001 = dot(pgGradient(i + ivec3(0, 0, 1), seed), f - vec3(0, 0, 1));
    float n101 = dot(pgGradient(i + ivec3(1, 0, 1), seed), f - vec3(1, 0, 1));
    float n011 = dot(pgGradient(i + ivec3(0, 1, 1), seed), f - vec3(0, 1, 1));
    float n111 = dot(pgGradient(i + ivec3(1, 1, 1), seed), f - vec3(1, 1, 1));
    float nx00 = mix(n000, n100, u.x);
    float nx10 = mix(n010, n110, u.x);
    float nx01 = mix(n001, n101, u.x);
    float nx11 = mix(n011, n111, u.x);
    return mix(mix(nx00, nx10, u.y), mix(nx01, nx11, u.y), u.z) * 1.6;
}

// Rotation entre octaves : évite que les réseaux successifs s'alignent.
const mat3 PG_OCTAVE_ROTATION = mat3(
    0.00, 0.80, 0.60,
    -0.80, 0.36, -0.48,
    -0.60, -0.48, 0.64
);

// fBm en km : `wavelength_km` est la longueur d'onde de la première octave.
// Résultat d'écart-type ~1 (mesuré : 0.16-0.19 avant normalisation).
// Gain 0.58 : dimension fractale proche de celle des limites de végétation
// observées (contours très dentelés, pas de lignes lisses).
float pgFbmKm(vec3 p_km, float wavelength_km, int octaves, uint seed) {
    vec3 p = p_km / wavelength_km;
    float amplitude = 1.0;
    float total = 0.0;
    float norm = 0.0;
    for (int i = 0; i < octaves; ++i) {
        total += pgGradientNoise(p, seed + uint(i) * 0x632BE5ABu) * amplitude;
        norm += amplitude;
        amplitude *= 0.58;
        p = PG_OCTAVE_ROTATION * p * 2.03;
    }
    return total / (norm * 0.17);
}

// Lueur d'un lac ou d'une mer de lave : croûte sombre fissurée, fissures
// incandescentes (réseau de crêtes |bruit| à quelques km) et bordures plus
// vives où la croûte se brise contre la rive. Renvoie la fraction lumineuse.
float lavaGlow(vec3 p_km, float depth_m) {
    uint seed = params.render_seed * 0x2C1B3C6Du + 0x297A2D39u;
    float n1 = pgGradientNoise(p_km / 16.0, seed);
    float n2 = pgGradientNoise(p_km / 5.0, seed + 7u);
    float cracks = 1.0 - smoothstep(0.0, 0.035, abs(n1 + n2 * 0.30));
    float shore = 1.0 - smoothstep(10.0, 220.0, depth_m);
    return clamp(cracks * 0.70 + shore * 0.45, 0.0, 1.0);
}

// Point de la cellule sur la sphère réelle, en km.
vec3 surfacePointKm(ivec2 pos, int w, int h) {
    return pg_cell_sphere_point(pos, uint(w), uint(h), planetRadiusKm(w, h));
}

// Variabilité sous-maille du rendu, en unités physiques :
//   x = écart d'humidité (indice G) : sols, micro-climats, feux, cultures...
//   y = écart de température (°C) : limites de forêt et de neige dentelées.
//   z = mouchetage fin de la canopée (-1..1).
//   w = province géologique des sols (-1..1), à l'échelle de centaines de km.
// Une déformation de domaine (~25 km) donne aux contours une forme lobée
// plutôt que l'aspect « nuage » d'un bruit simple.
vec4 surfaceVariability(ivec2 pos, int w, int h) {
    vec3 p = surfacePointKm(pos, w, h);
    uint seed = params.render_seed * 0x27D4EB2Du + 0x165667B1u;
    vec3 warp = vec3(
        pgFbmKm(p, 260.0, 3, seed + 11u),
        pgFbmKm(p + vec3(91.7, 13.3, 47.1), 260.0, 3, seed + 23u),
        pgFbmKm(p + vec3(27.9, 71.3, 5.9), 260.0, 3, seed + 37u)
    );
    vec3 q = p + warp * 28.0;
    float ecotone = pgFbmKm(q, 140.0, 7, seed + 101u);
    float thermal = pgFbmKm(q + vec3(311.0, 17.0, 93.0), 90.0, 5, seed + 211u);
    float mottle = pgFbmKm(p, 6.0, 3, seed + 307u);
    float geology = pgFbmKm(q, 520.0, 3, seed + 401u);
    return vec4(
        ecotone * 0.065,                  // écart-type 0.065 d'indice G
        thermal * 1.0,                    // écart-type 1 °C
        clamp(mottle, -2.0, 2.0),
        clamp(geology * 0.6, -1.0, 1.0)
    );
}

// Indice topographique d'humidité TWI = ln(a / tan β) (Beven & Kirkby 1979).
// river_flux vaut précipitation (m/an) × surface drainée (km²) : la surface
// amont se déduit en divisant par la pluie locale. Fonds de vallée et
// plaines alluviales concentrent l'eau ; crêtes et versants raides la perdent.
// Le débit est moyenné en log sur 3x3 cellules : sur un versant régulier,
// l'écoulement D8 forme des filets parallèles d'une cellule qui, lus tels
// quels, hachureraient les pentes de diagonales.
float drainageLogFlux(ivec2 pos, int w, int h) {
    float total = 0.0;
    float weight_sum = 0.0;
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            float weight = (ox == 0 && oy == 0) ? 4.0 : ((ox == 0 || oy == 0) ? 2.0 : 1.0);
            float f = imageLoad(river_flux, wrappedPosition(pos + ivec2(ox, oy), w, h)).r;
            total += log(max(f, 1e-4)) * weight;
            weight_sum += weight;
        }
    }
    return total / weight_sum;
}

float topographicWetnessIndex(float log_flux, float humidity_g, float slope_mm, vec2 cell_m) {
    float g = clamp(humidity_g, 0.0, 0.95);
    float precipitation_m = g / (1.0 - g);
    float cell_area_km2 = cell_m.x * cell_m.y * 1e-6;
    float upstream_cells = max(exp(log_flux) / max(precipitation_m * cell_area_km2, 0.03), 1.0);
    float contour_km = max(0.5 * (cell_m.x + cell_m.y) * 0.001, 0.05);
    float specific_area_m = upstream_cells * cell_area_km2 / contour_km * 1000.0;
    return log(specific_area_m / max(slope_mm, 0.002));
}

// Bornes de l'indice TWI (ln m), calées sur la carte d'audit (2507×1254) :
// 5e centile des terres 9.1 (crêtes, versants drainés), médiane 11.2,
// 95e centile 15.9 (plaines alluviales, fonds de vallée).
const float TWI_DRY = 8.8;
const float TWI_WET = 14.5;
// smoothstep(TWI_DRY, TWI_WET) vaut ~0.4 à la médiane : modulation centrée.
const float TWI_MEDIAN_RAMP = 0.40;
// Indice G minimal le long d'un grand fleuve (~700 mm/an équivalents).
const float RIPARIAN_HUMIDITY = 0.42;

// Corridor ripicole : forêts-galeries et plaines irriguées le long des cours
// d'eau établis (le Nil en plein désert). Largeur croissante avec le débit,
// de ~1 km pour une rivière à ~3,5 km de part et d'autre d'un grand fleuve.
// Le corridor ne s'étend que sur la plaine inondable (cellules à moins de
// quelques dizaines de mètres au-dessus du lit) et sa portée varie avec le
// bruit `jitter` : il épouse la vallée au lieu de tracer un liseré de largeur
// constante, qui se lisait comme un contour dessiné.
float riparianCorridor(ivec2 pos, int w, int h, float jitter) {
    float here = elevationAt(pos, w, h);
    float threshold = max(params.river_threshold, 1e-3);
    float lo = log(threshold * 0.35);
    float hi = log(threshold * 25.0);
    float corridor = 0.0;
    for (int oy = -4; oy <= 4; ++oy) {
        for (int ox = -4; ox <= 4; ++ox) {
            float d = length(vec2(ox, oy));
            if (d > 4.3) {
                continue;
            }
            float flux = imageLoad(river_flux, wrappedPosition(pos + ivec2(ox, oy), w, h)).r;
            if (flux <= threshold * 0.35) {
                continue;
            }
            float strength = smoothstep(lo, hi, log(flux));
            float reach = mix(1.1, 3.6, strength) * clamp(0.75 + jitter * 0.35, 0.35, 1.3);
            float falloff = 1.0 - smoothstep(reach * 0.25, reach, d);
            float bed = imageLoad(geo_texture, wrappedPosition(pos + ivec2(ox, oy), w, h)).r;
            float floodplain = 1.0 - smoothstep(6.0, mix(30.0, 80.0, strength), here - bed);
            corridor = max(corridor, mix(0.20, 0.75, strength) * falloff * floodplain);
        }
    }
    return corridor;
}

// Palette rocheuse satellite : terres basses sourdes, reliefs bruns/gris et
// sommets minéraux. Elle reste volontairement moins claire qu'une hypsométrie
// scolaire afin de se fondre sous la végétation et l'ombrage.
vec3 terranLandHypsometry(float relative_height) {
    const vec3 COAST = vec3(0.31, 0.34, 0.20);
    const vec3 LOWLAND = vec3(0.35, 0.35, 0.21);
    const vec3 UPLAND = vec3(0.43, 0.38, 0.24);
    const vec3 HIGHLAND = vec3(0.50, 0.43, 0.31);
    const vec3 MOUNTAIN = vec3(0.57, 0.52, 0.43);
    const vec3 SUMMIT = vec3(0.70, 0.69, 0.64);

    vec3 color = mix(COAST, LOWLAND, smoothstep(0.0, 220.0, relative_height));
    color = mix(color, UPLAND, smoothstep(220.0, 900.0, relative_height));
    color = mix(color, HIGHLAND, smoothstep(900.0, 2200.0, relative_height));
    color = mix(color, MOUNTAIN, smoothstep(2200.0, 3800.0, relative_height));
    return mix(color, SUMMIT, smoothstep(3800.0, 6200.0, relative_height));
}

// Les biomes sont des catégories utiles pour l'analyse, mais leurs frontières
// ne sont pas des frontières de couleur dans la nature. Cette moyenne spatiale
// construit une nuance écologique douce, sans mélanger la terre avec l'eau.
// Capacité écologique dérivée de l'intervalle de précipitation du biome.
// L'humidité instantanée peut reverdir légèrement un désert après une pluie,
// mais ne doit pas lui donner la couverture végétale d'une forêt.
float biomeVegetationCapacity(BiomeData biome) {
    return smoothstep(0.30, 0.66, biome.humid_max);
}

vec3 smoothedBiomeMaterial(
    ivec2 pos,
    int w,
    int h,
    vec3 fallback,
    float fallback_vegetation_capacity,
    out float vegetation_capacity
) {
    // Teinte écologique moyenne sur un voisinage 5x5 de cellules (~2 km) :
    // elle ne porte que 7 % de la couleur et adoucit seulement le pas
    // catégoriel d'un pixel. L'humidité n'est plus filtrée ici : l'ancien
    // filtre (pas de 3 cellules, ~9 km) transformait les isohyètes en taches.
    vec3 accumulated = vec3(0.0);
    float accumulated_capacity = 0.0;
    float total_weight = 0.0;
    for (int oy = -2; oy <= 2; ++oy) {
        for (int ox = -2; ox <= 2; ++ox) {
            ivec2 sample_pos = wrappedPosition(pos + ivec2(ox, oy), w, h);
            if (imageLoad(water_colored, sample_pos).a > 0.0) {
                continue;
            }
            uint sample_id = imageLoad(biome_id, sample_pos).r;
            if (sample_id >= biome_count) {
                continue;
            }
            float distance_sq = float(ox * ox + oy * oy);
            float weight = 1.0 / (1.0 + distance_sq * 0.72);
            accumulated += biomes[sample_id].color.rgb * weight;
            accumulated_capacity += biomeVegetationCapacity(biomes[sample_id]) * weight;
            total_weight += weight;
        }
    }
    if (total_weight > 0.0) {
        vegetation_capacity = accumulated_capacity / total_weight;
        return accumulated / total_weight;
    }
    vegetation_capacity = fallback_vegetation_capacity;
    return fallback;
}

// Surface terrestre pilotée par des valeurs physiques continues. Le biome
// n'apporte plus qu'une faible nuance, ce qui transforme ses frontières nettes
// en écotones. L'altitude expose progressivement la roche puis la neige.
// `soil_context` : x = mouchetage de la canopée (-1..1), y = province
// géologique des sols (-1..1), z = planéité (1 = plaine, 0 = versant raide),
// w = bruit fractal d'écotones (écart-type ~1, 140 km à ~1 km).
vec3 terranClimateSurface(
    vec3 biome_material,
    float temperature,
    float humidity,
    float relative_height,
    float biome_vegetation_capacity,
    vec4 soil_context
) {
    const float BIOME_TINT_STRENGTH = 0.07;
    float moisture = clamp(humidity, 0.0, 1.0);
    float sea_level_temperature = temperature + max(relative_height, 0.0) * 0.0065;
    float heat = smoothstep(7.0, 34.0, sea_level_temperature);
    // Aridité sur l'indice G = P / (P + 1000 mm) du climat physique (L10) :
    // G 0.09 = 100 mm/an (désert vrai), G 0.33 = 500 mm/an (fin de la steppe).
    // Les steppes et savanes semi-arides (250-500 mm) restent herbeuses,
    // ocre-olive, et non du sable : seul l'hyperaride devient sable clair.
    float climate_dryness = 1.0 - smoothstep(0.09, 0.36, moisture);
    float biome_dryness = 1.0 - smoothstep(
        0.08,
        0.82,
        clamp(biome_vegetation_capacity, 0.0, 1.0)
    );
    // Le climat continu porte l'essentiel de l'aridité. Le biome ne fournit
    // qu'une mémoire écologique faible, sans créer de grands aplats catégoriels.
    float aridity = clamp(climate_dryness * 0.84 + biome_dryness * 0.16, 0.0, 1.0);

    // Couleurs de référence (sRGB affiché) relevées sur les mosaïques Blue
    // Marble : sols tempérés brun-gris, steppes ocre, Sahara/Arabie sable
    // clair, toundra brun-gris (lot L13).
    const vec3 COOL_SOIL = vec3(0.30, 0.28, 0.21);
    const vec3 WARM_SOIL = vec3(0.47, 0.36, 0.23);
    // Provinces géologiques : regs ferrugineux rougeâtres d'un côté, sols
    // calcaires ou sableux pâles de l'autre (Sahara, Australie, Arabie ne
    // sont jamais d'un seul aplat beige).
    float geology = soil_context.y;
    vec3 ARID_SOIL = vec3(0.64, 0.53, 0.36) + geology * vec3(0.045, 0.012, -0.025);
    vec3 DESERT_SAND = vec3(0.82, 0.67, 0.46) + geology * vec3(0.030, -0.020, -0.045);
    // Sol froid (toundra, désert polaire) : graviers gris-brun gélifractés.
    // Un sol beige ou sableux exige de la chaleur : le froid sec ne produit
    // pas de sable clair (îles arctiques, vallées sèches antarctiques).
    const vec3 POLAR_BARREN = vec3(0.33, 0.32, 0.29);
    float soil_warmth = smoothstep(-6.0, 9.0, sea_level_temperature);
    vec3 soil = mix(COOL_SOIL, WARM_SOIL, heat);
    soil = mix(soil, ARID_SOIL, smoothstep(0.12, 0.70, aridity) * soil_warmth);
    soil = mix(soil, POLAR_BARREN, (1.0 - soil_warmth) * smoothstep(0.20, 0.70, aridity) * 0.85);
    // Le sable clair s'accumule dans les bassins plats (ergs) ; les versants
    // et plateaux disséqués restent des regs et hamadas plus sombres.
    float hot_desert = smoothstep(0.80, 0.99, aridity)
        * smoothstep(8.0, 31.0, sea_level_temperature)
        * mix(0.45, 1.0, soil_context.z);
    soil = mix(soil, DESERT_SAND, hot_desert * 0.82);

    // Végétation : taïga vert sombre légèrement bleuté, prairies tempérées
    // vert-olive, savanes jaune-olive, forêts tempérées vert franc, forêts
    // tropicales vert profond (lot L13).
    const vec3 BOREAL = vec3(0.10, 0.17, 0.10);
    const vec3 TUNDRA = vec3(0.36, 0.35, 0.26);
    const vec3 GRASSLAND = vec3(0.30, 0.38, 0.17);
    const vec3 SAVANNA = vec3(0.47, 0.44, 0.23);
    const vec3 TEMPERATE_FOREST = vec3(0.10, 0.25, 0.08);
    const vec3 TROPICAL_FOREST = vec3(0.05, 0.19, 0.05);
    vec3 open_vegetation = mix(TUNDRA, GRASSLAND, smoothstep(-4.0, 10.0, sea_level_temperature));
    // Herbe sèche des savanes et steppes chaudes : jaunit avec la chaleur
    // quand l'humidité baisse.
    open_vegetation = mix(
        open_vegetation,
        SAVANNA,
        smoothstep(14.0, 26.0, sea_level_temperature) * (1.0 - smoothstep(0.30, 0.55, moisture))
    );
    vec3 forest = mix(BOREAL, TEMPERATE_FOREST, smoothstep(-2.0, 10.0, sea_level_temperature));
    forest = mix(forest, TROPICAL_FOREST, smoothstep(18.0, 27.0, sea_level_temperature));
    vec3 vegetation_color = mix(open_vegetation, forest, smoothstep(0.34, 0.62, moisture));
    float growing_temperature = smoothstep(-9.0, 5.0, temperature);
    // Seuils calés sur l'indice d'humidité G = P / (P + 1000 mm) du lot L10 :
    // G = 0.2 (250 mm/an) = steppe clairsemée, G = 0.45 (800 mm/an) = couvert
    // continu, G = 0.6 (1500 mm/an) = forêt dominante. Les anciennes rampes
    // multipliées laissaient le sol nu dominer jusqu'à ~1000 mm/an et
    // donnaient un aplat olive-boueux sur tous les continents (lot L13).
    float vegetation_cover = smoothstep(0.06, 0.40, moisture) * growing_temperature;
    vegetation_cover *= 1.0 - aridity * 0.65;

    // Après une pluie intense, un désert peut brièvement reverdir, mais seule
    // une faible fraction du sol porte cette végétation. Le maximum conserve
    // cette exception sans laisser l'humidité brute écraser l'identité aride.
    float ephemeral_greenup = smoothstep(0.68, 0.88, moisture) * 0.18;
    float climate_capacity = smoothstep(0.04, 0.45, moisture);
    float ecological_capacity = mix(
        climate_capacity,
        clamp(biome_vegetation_capacity, 0.0, 1.0),
        0.16
    );
    ecological_capacity = max(ecological_capacity, ephemeral_greenup);
    vegetation_cover *= ecological_capacity;
    // Mouchetage de la canopée (clairières, brûlis, peuplements) : une forêt
    // vue d'orbite n'est jamais d'un vert uniforme.
    vegetation_cover = clamp(vegetation_cover * (1.0 + soil_context.x * 0.12), 0.0, 1.0);

    vec3 surface = mix(soil, vegetation_color, vegetation_cover * 0.90);
    surface = mix(surface, biome_material, BIOME_TINT_STRENGTH);

    const vec3 COOL_ROCK = vec3(0.34, 0.34, 0.31);
    const vec3 WARM_ROCK = vec3(0.47, 0.39, 0.30);
    vec3 exposed_rock = mix(COOL_ROCK, WARM_ROCK, heat);
    float rock_cover = smoothstep(1450.0, 3500.0, relative_height) * 0.56;
    surface = mix(surface, exposed_rock, rock_cover);

    // La limite climatique varie avec la température au niveau de la mer,
    // tandis que le seuil de très haute altitude garantit des sommets enneigés
    // même dans une chaîne tropicale sèche (Andes/Himalaya).
    float snow_line = mix(
        700.0,
        4400.0,
        smoothstep(-10.0, 32.0, sea_level_temperature)
    );
    float climatic_mountain_snow = smoothstep(
        snow_line - 500.0,
        snow_line + 420.0,
        relative_height
    );
    float high_altitude_snow = smoothstep(3300.0, 4700.0, relative_height);
    float mountain_snow = max(climatic_mountain_snow, high_altitude_snow);
    float permanent_ice = (
        1.0 - smoothstep(-16.0, -6.0, temperature)
    ) * smoothstep(0.22, 0.58, moisture);
    float snow_cover = max(mountain_snow, permanent_ice);
    const vec3 SNOW = vec3(0.93, 0.95, 0.945);
    return mix(surface, SNOW, snow_cover * 0.96);
}

vec3 terranWaterHypsometry(float depth, vec3 source_water) {
    // Vue orbitale stylisée : bleu côtier lisible, puis bleu marine profond.
    // Le rendu reste volontairement un peu plus clair que les pixels d'une
    // photographie spatiale, avant l'assombrissement appliqué à l'export.
    // Calibrée sur les mosaïques Blue Marble (lot L13) : le turquoise n'existe
    // que sous quelques dizaines de mètres d'eau (lagons, bancs) ; le plateau
    // continental (50-200 m) est déjà d'un bleu sourd, l'océan ouvert presque
    // noir-bleu. L'ancienne rampe 80-1200 m peignait tout le plateau en
    // turquoise clair et noyait les côtes.
    //
    // Correctif « effet arcade » : la couleur suit la profondeur réelle au
    // lieu d'une rampe 150-1500 m qui étalait un halo flou autour des côtes.
    // Correctif « taches d'eau peu profonde » : l'ancien plateau (aplat
    // turquoise jusqu'à ~70 m, puis rupture nette 140-400 m) dessinait de
    // larges taches claires à bord dur, surtout sur les mers intérieures et les
    // plaines noyées. Le turquoise ne subsiste plus que sur quelques mètres
    // d'eau (liseré côtier) ; ensuite chaque palier fond dans le suivant par
    // des rampes qui se recouvrent, sans bord visible entre plateau et talus.
    const vec3 COAST = vec3(0.075, 0.190, 0.250);
    const vec3 SHALLOW = vec3(0.056, 0.150, 0.222);
    const vec3 SHELF = vec3(0.040, 0.112, 0.200);
    const vec3 SLOPE = vec3(0.026, 0.084, 0.192);
    const vec3 MID = vec3(0.020, 0.064, 0.168);
    const vec3 DEEP = vec3(0.012, 0.040, 0.125);
    vec3 color = mix(COAST, SHALLOW, smoothstep(0.0, 18.0, depth));
    color = mix(color, SHELF, smoothstep(10.0, 160.0, depth));
    color = mix(color, SLOPE, smoothstep(120.0, 1100.0, depth));
    color = mix(color, MID, smoothstep(600.0, 2500.0, depth));
    color = mix(color, DEEP, smoothstep(2000.0, 5000.0, depth));
    return mix(color, source_water, 0.03);
}

// Provinces des mondes sans vie, moyennées sur 3x3 cellules pour adoucir le pas
// d'un pixel : x = plaine de lave, y = éjectas frais, z = fossé.
vec3 dryContext(ivec2 pos, int w, int h) {
    vec3 total = vec3(0.0);
    float weight_sum = 0.0;
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            float weight = (ox == 0 && oy == 0) ? 4.0 : ((ox == 0 || oy == 0) ? 2.0 : 1.0);
            float encoded = imageLoad(geo_texture, wrappedPosition(pos + ivec2(ox, oy), w, h)).b;
            uint units = dry_units(encoded);
            total += weight * vec3(
                (units & DRY_LAVA) != 0u ? 1.0 : 0.0,
                dry_rays(encoded),
                (units & DRY_CANYON) != 0u ? 1.0 : 0.0
            );
            weight_sum += weight;
        }
    }
    return total / weight_sum;
}

vec3 planetaryLandSurface(
    vec3 biome_material,
    float temperature,
    float humidity,
    float relative_height,
    float biome_vegetation_capacity,
    uint atmosphere_type,
    vec4 soil_context,
    vec3 dry_context
) {
    if (atmosphere_type == 0u) {
        return terranClimateSurface(
            biome_material,
            temperature,
            humidity,
            relative_height,
            biome_vegetation_capacity,
            soil_context
        );
    }

    // Palettes non terrestres recalées sur des images réelles (correctif
    // « effet arcade ») : les biomes n'apportent plus qu'une faible teinte
    // (biome_identity ~0.1) car leurs aplats catégoriels à bord net faisaient
    // l'aspect « jeu ». La couleur vient du matériau physique, modulé par la
    // province géologique (soil_context.y), la pente (soil_context.z) et le
    // mouchetage fin (soil_context.x), comme pour le type terrestre.
    float moisture = clamp(humidity, 0.0, 1.0);
    float height_factor = smoothstep(200.0, 4200.0, relative_height);
    float mottle = soil_context.x;
    float geology = soil_context.y;
    float steepness = 1.0 - soil_context.z;
    vec3 physical_surface;
    float biome_identity;

    if (atmosphere_type == 1u) {
        // Toxique (Vénus, Venera 13-14 et Magellan) : plaines de basalte
        // brun-gris, coulées plus sombres, téssères des hauts plateaux plus
        // claires et rugueuses, sommets couverts d'un givre métallique clair.
        vec3 plains = vec3(0.37, 0.28, 0.19);
        vec3 young_flows = vec3(0.23, 0.18, 0.14);
        vec3 tessera = vec3(0.50, 0.40, 0.29);
        vec3 metal_frost = vec3(0.64, 0.60, 0.54);
        physical_surface = mix(plains, young_flows, smoothstep(0.10, 0.55, -geology + soil_context.w * 0.18 + mottle * 0.04));
        physical_surface = mix(physical_surface, tessera, max(height_factor * 0.8, steepness * 0.45));
        physical_surface = mix(physical_surface, metal_frost, smoothstep(3200.0, 5200.0, relative_height) * 0.8);
        // Dépôts acides des bassins humides : assombrissement léger.
        physical_surface *= 1.0 - smoothstep(0.35, 0.85, moisture) * 0.18;
        biome_identity = 0.10;
    } else if (atmosphere_type == 2u) {
        // Volcanique (Io, Hawaï, Islande) : basalte frais presque noir,
        // coulées anciennes gris-brun, oxydes rouille sur les reliefs âgés et
        // dépôts de soufre jaune pâle autour des bouches.
        vec3 fresh_basalt = vec3(0.09, 0.09, 0.10);
        vec3 old_flow = vec3(0.22, 0.20, 0.19);
        vec3 oxide = vec3(0.38, 0.23, 0.15);
        vec3 sulfur = vec3(0.78, 0.70, 0.34);
        physical_surface = mix(fresh_basalt, old_flow, smoothstep(-0.55, 0.45, geology + mottle * 0.25));
        physical_surface = mix(physical_surface, oxide, height_factor * 0.55 + steepness * 0.15);
        float vents = smoothstep(1.85, 2.0, mottle) * smoothstep(0.3, 0.8, geology);
        physical_surface = mix(physical_surface, sulfur, vents * 0.75);
        biome_identity = 0.10;
    } else if (atmosphere_type == 3u) {
        // Sans atmosphère (Lune, LRO) : mers de basalte sombres dans les
        // bassins, hauts plateaux d'anorthosite clairs, gris neutre très
        // légèrement chaud. Les versants raides exposent un régolithe frais
        // plus clair (parois de cratères).
        vec3 mare = vec3(0.21, 0.21, 0.21);
        vec3 regolith = vec3(0.42, 0.41, 0.40);
        vec3 highland = vec3(0.60, 0.59, 0.56);
        physical_surface = mix(regolith, highland, smoothstep(-1800.0, 1600.0, relative_height + 500.0 * geology));
        // Mers : la lave réellement déposée par dry_relief.glsl. Les coulées
        // successives n'ont pas toutes la même teinte.
        physical_surface = mix(physical_surface, mare * (1.0 + 0.16 * geology), dry_context.x * 0.92);
        physical_surface += vec3(steepness * 0.07);
        // Éjectas frais : régolithe pas encore noirci par l'espace.
        physical_surface = mix(physical_surface, vec3(0.80, 0.79, 0.76), dry_context.y * 0.55);
        biome_identity = 0.08;
    } else if (atmosphere_type == 4u) {
        // Monde mort / irradié : cendres gris-brun, sols rouille, forêts
        // mortes gris-olive sombre là où l'humidité reste, croûtes de sel
        // claires dans les cuvettes sèches et plates.
        float heat = smoothstep(5.0, 55.0, temperature);
        vec3 ash = vec3(0.39, 0.37, 0.34);
        vec3 rust = vec3(0.46, 0.34, 0.25);
        vec3 dead_forest = vec3(0.23, 0.23, 0.19);
        vec3 salt = vec3(0.70, 0.68, 0.64);
        physical_surface = mix(ash, rust, clamp(heat * 0.6 + geology * 0.35, 0.0, 1.0));
        physical_surface = mix(physical_surface, dead_forest, smoothstep(0.32, 0.70, moisture) * 0.8);
        float salt_pan = (1.0 - smoothstep(0.06, 0.20, moisture)) * soil_context.z
            * (1.0 - smoothstep(0.0, 400.0, relative_height));
        physical_surface = mix(physical_surface, salt, salt_pan * 0.7);
        physical_surface = mix(physical_surface, vec3(0.47, 0.44, 0.40), height_factor * 0.30);
        biome_identity = 0.10;
    } else if (atmosphere_type == 5u) {
        // Stérile / martien (Mars Global Surveyor, Viking) : poussière ocre
        // « caramel » dans les régions claires, provinces de basalte sombre
        // (Syrtis Major) à grande échelle, versants moins poudrés et donc
        // plus sombres. Le froid ne grise pas la poussière.
        vec3 bright_dust = vec3(0.71, 0.48, 0.31);
        vec3 dark_basalt = vec3(0.36, 0.26, 0.19);
        vec3 slope_rock = vec3(0.50, 0.35, 0.25);
        vec3 highland = vec3(0.64, 0.43, 0.29);
        // Bord dentelé par le mouchetage fin : sur Mars, les régions sombres
        // s'effilochent en traînées de vent, pas en taches à bord flou.
        float dark_region = smoothstep(0.15, 0.60, -geology + soil_context.w * 0.20 + mottle * 0.04);
        physical_surface = mix(bright_dust, dark_basalt, dark_region);
        physical_surface = mix(physical_surface, highland, height_factor * 0.35);
        // Fonds de fossé et de cratère : sable basaltique piégé.
        physical_surface = mix(physical_surface, dark_basalt, dry_context.z * 0.45);
        physical_surface = mix(physical_surface, bright_dust * 1.08, dry_context.y * 0.35);
        physical_surface = mix(physical_surface, slope_rock, steepness * 0.55);
        biome_identity = 0.10;
    } else {
        physical_surface = biome_material;
        biome_identity = 1.0;
    }
    physical_surface = clamp(physical_surface * (1.0 + mottle * 0.035), vec3(0.0), vec3(1.0));

    // Le matériau de biome est lissé spatialement : il donne l'identité
    // locale sans produire de frontières de couleur artificiellement nettes.
    return mix(physical_surface, biome_material, biome_identity);
}

vec3 planetaryWaterSurface(float depth, vec3 source_water, uint atmosphere_type) {
    if (atmosphere_type == 0u) {
        return terranWaterHypsometry(depth, source_water);
    }

    vec3 shallow;
    vec3 deep;
    float source_identity;
    // Correctif « effet arcade » : liquides sombres vus d'orbite plutôt que
    // des aplats vert olive ou orange uniformes.
    if (atmosphere_type == 1u) {
        // Mers acides : brun-ambre sombre (aérosols soufrés en suspension).
        shallow = vec3(0.21, 0.16, 0.10);
        deep = vec3(0.08, 0.065, 0.05);
        source_identity = 0.08;
    } else if (atmosphere_type == 2u) {
        // Lave : croûte refroidie sombre ; la lueur des fissures est ajoutée
        // dans main() (lavaGlow) car elle dépend de la position.
        shallow = vec3(0.17, 0.08, 0.05);
        deep = vec3(0.10, 0.055, 0.045);
        source_identity = 0.06;
    } else if (atmosphere_type == 4u) {
        // Eaux mortes : gris-vert turbide, presque noir au large.
        shallow = vec3(0.20, 0.21, 0.18);
        deep = vec3(0.06, 0.08, 0.08);
        source_identity = 0.10;
    } else {
        return source_water;
    }
    vec3 depth_color = mix(shallow, deep, smoothstep(120.0, 4800.0, depth));
    return mix(depth_color, source_water, source_identity);
}

// Couverture de neige/givre terrestre, distincte du masque ice_caps. Elle ne
// dépend pas du nom du biome : la température permet le gel, l'humidité fournit
// le condensat et l'altitude favorise l'accumulation et la conservation.
float landCryosphereCoverage(
    float temperature,
    float humidity,
    float relative_height,
    uint atmosphere_type
) {
    float coldness;
    if (atmosphere_type == 1u) {
        coldness = 1.0 - smoothstep(-55.0, -38.0, temperature);
    } else if (atmosphere_type == 3u) {
        coldness = 1.0 - smoothstep(-165.0, -125.0, temperature);
    } else if (atmosphere_type == 5u) {
        float water_frost = 1.0 - smoothstep(-58.0, -38.0, temperature);
        float carbon_frost = 1.0 - smoothstep(-105.0, -78.0, temperature);
        coldness = max(water_frost * 0.72, carbon_frost);
    } else {
        // Terran, volcanique et monde mort : le givre reste de l'eau et ne
        // peut apparaître que dans leurs régions localement froides.
        coldness = 1.0 - smoothstep(-5.0, 1.5, temperature);
    }

    float moisture_supply = smoothstep(0.035, 0.58, clamp(humidity, 0.0, 1.0));
    float height_retention = smoothstep(650.0, 3900.0, max(relative_height, 0.0));
    float orographic_supply = height_retention * mix(0.10, 0.62, moisture_supply);
    float dry_deposition = 0.0;
    if (atmosphere_type == 3u) {
        dry_deposition = coldness * 0.46; // dépôts dans les pièges froids
    } else if (atmosphere_type == 5u) {
        dry_deposition = coldness * 0.34; // givre polaire / CO2
        // Calotte permanente (plateaux polaires de Mars).
        dry_deposition = max(dry_deposition, 1.0 - smoothstep(-92.0, -82.0, temperature));
    } else if (temperature < -14.0) {
        dry_deposition = 0.08;
    }

    float condensate_supply = clamp(
        moisture_supply * 0.82 + orographic_supply + dry_deposition,
        0.0,
        1.0
    );
    float retention = mix(0.72, 1.0, height_retention);
    float coverage = coldness * condensate_supply * retention;
    if (atmosphere_type == 0u || atmosphere_type == 4u) {
        // Calotte permanente : sous environ -15 °C de moyenne annuelle, la
        // neige ne fond jamais et s'accumule même avec très peu de
        // précipitations (Antarctique, Groenland). Un sol polaire nu et beige
        // n'existe que dans des cas rares (vallées sèches) ignorés ici.
        // Entre -7 et -15 °C, les terres maritimes (Svalbard, archipel
        // canadien) sont déjà largement englacées ou enneigées l'essentiel de
        // l'année : la rampe démarre plus tôt que l'ancienne (-8 °C).
        float ice_sheet = 1.0 - smoothstep(-15.0, -6.0, temperature);
        coverage = max(coverage, ice_sheet);
    }
    return clamp(coverage, 0.0, 1.0);
}

// ============================================================================
// PETITES ÉTENDUES D'EAU INTÉRIEURES (audit V3, lot L13)
// ============================================================================
// Diagnostic sur la carte de l'audit (2507×1254, graine 2577655122) : 5087
// étendues d'eau non reliées à l'océan, dont 81 % d'eau douce, 46 % d'une seule
// cellule et 81 % de moins de 10 km², la plupart dans des cuvettes du bruit de
// relief sous le niveau de la mer (altitude médiane du fond -57 m). Ce sont des
// creux de quelques mètres remplis par l'hydrologie, pas de vrais lacs : la
// donnée water_mask n'est pas modifiée (bilan hydrique, lots L9/L11), mais le
// rendu les montre comme des zones humides plutôt que comme des taches d'eau
// libre turquoise.
//
// Une étendue est « petite » si aucun point d'un cercle de rayon
// SMALL_WATER_RADIUS_KM autour de la cellule n'est de l'eau : elle tient alors
// dans un disque d'environ 40 km². L'océan et les grands lacs touchent
// toujours le cercle et sont rendus normalement.
const float SMALL_WATER_RADIUS_KM = 3.5;
// Profondeur apparente des eaux douces (lacs et rivières) : sombres comme vues
// d'orbite, sans prendre le turquoise des hauts-fonds marins.
const float FRESHWATER_DISPLAY_DEPTH_M = 700.0;

// Visibilité du modelé du fond sous l'eau : nette sur les plateaux et talus,
// effacée avec la profondeur (la colonne d'eau absorbe la lumière du fond).
float bathymetricReliefScale(float depth_m) {
    return mix(1.6, 0.55, smoothstep(60.0, 3500.0, depth_m));
}

// Profondeur de la mer lissée pour la seule teinte : la couleur de l'eau
// suit la profondeur moyenne sur quelques kilomètres, pas la valeur exacte de la
// cellule. Sans cela, les ruptures du fond (plateau, talus, cuvettes) se
// voyaient comme des bords nets et des taches claires sur fond sombre. La terre
// voisine compte pour 0 m (la teinte s'éclaircit naturellement près du rivage).
// La donnée de hauteur n'est pas modifiée.
float smoothedSeaDepth(ivec2 pos, int w, int h, float center_depth) {
    float sum = center_depth * 2.0;
    float weight = 2.0;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) {
                continue;
            }
            float d = 1.0 / float(dx * dx + dy * dy);
            sum += max(params.sea_level - elevationAt(pos + ivec2(dx, dy) * 2, w, h), 0.0) * d;
            sum += max(params.sea_level - elevationAt(pos + ivec2(dx, dy) * 4, w, h), 0.0) * d * 0.6;
            weight += d * 1.6;
        }
    }
    return sum / weight;
}

bool isWaterAt(ivec2 p, int w, int h) {
    return imageLoad(water_colored, wrappedPosition(p, w, h)).a > 0.0;
}

bool isSmallEnclosedWater(ivec2 pos, int w, int h) {
    vec2 cell_km = cellSizeM(pos, w, h) * 0.001;
    // 16 points : espacement d'environ 1 km sur le cercle, donc pas de trou
    // par lequel une étendue plus grande pourrait passer inaperçue.
    for (int i = 0; i < 16; ++i) {
        float a = float(i) * (PG_TAU / 16.0);
        vec2 offset_cells = vec2(cos(a), sin(a)) * SMALL_WATER_RADIUS_KM / max(cell_km, vec2(1e-3));
        offset_cells.x = clamp(offset_cells.x, -float(w) * 0.25, float(w) * 0.25);
        ivec2 offset = ivec2(round(offset_cells));
        if (offset == ivec2(0)) {
            continue;
        }
        if (isWaterAt(pos + offset, w, h)) {
            return false;
        }
    }
    return true;
}

bool isFreshwater(vec3 water_rgb, uint atmo) {
    return distance(water_rgb, freshwaterSourceColor(atmo)) < 0.03;
}

// ============================================================================
// MAIN
// ============================================================================

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    
    int w = int(params.width);
    int h = int(params.height);
    
    if (pos.x >= w || pos.y >= h) {
        return;
    }
    
    // === READ TEXTURES ===
    vec4 biome = imageLoad(biome_colored, pos);
    vec4 water = imageLoad(water_colored, pos);
    float flux = imageLoad(river_flux, pos).r;
    vec4 ice = imageLoad(ice_caps, pos);
    uint biome_index = imageLoad(biome_id, pos).r;
    uint river_bid = imageLoad(river_biome_id, pos).r;
    vec2 climate = imageLoad(climate_texture, pos).rg;
    float elevation = imageLoad(geo_texture, pos).r;
    float relative_height = elevation - params.sea_level;
    
    bool is_water_cell = water.a > 0.0;  // L'eau a alpha > 0 dans water_colored
    // Petite cuvette inondée : rendue comme une zone humide sur la surface
    // terrestre environnante (voir isSmallEnclosedWater).
    bool is_wetland = is_water_cell && isSmallEnclosedWater(pos, w, h);
    bool is_water = is_water_cell && !is_wetland;
    bool is_fresh_lake = is_water && isFreshwater(water.rgb, params.atmosphere_type);
    bool has_surface_ice = ice.a > 0.025;
    bool is_river = (river_bid != 0xFFFFFFFFu) &&
        (flux >= params.river_threshold);
    // === STEP 0: Contexte local à pleine résolution ===
    // Humidité et température « vues » par la surface : valeur locale du
    // climat (aucun filtre spatial), modulée par le drainage, l'exposition et
    // l'hétérogénéité des sols. Voir surfaceVariability().
    float display_humidity = climate.g;
    float display_temperature = climate.r;
    vec4 soil_context = vec4(0.0, 0.0, 1.0, 0.0);
    if (!is_water) {
        vec2 cell_m = cellSizeM(pos, w, h);
        vec2 gradient = surfaceGradient(pos, w, h);
        float slope = length(gradient);
        vec4 variability = surfaceVariability(pos, w, h);

        // Drainage : jusqu'à +0.066 d'indice G dans les fonds de vallée et
        // plaines alluviales, -0.044 sur les crêtes et versants raides.
        float twi = topographicWetnessIndex(drainageLogFlux(pos, w, h), climate.g, slope, cell_m);
        float drainage = (smoothstep(TWI_DRY, TWI_WET, twi) - TWI_MEDIAN_RAMP) * 0.11;

        // Exposition : aux latitudes moyennes, l'adret (versant tourné vers
        // l'équateur) est plus chaud et plus sec que l'ubac. Le repère image
        // a +y vers le sud.
        float latitude = pg_cell_latitude(pos, uint(w), uint(h));
        vec2 equatorward = vec2(0.0, latitude >= 0.0 ? 1.0 : -1.0);
        vec2 downhill = slope > 1e-6 ? -gradient / slope : vec2(0.0);
        float sun_facing = dot(downhill, equatorward)
            * smoothstep(0.02, 0.20, slope)
            * smoothstep(0.12, 0.55, abs(latitude));

        display_humidity = clamp(
            climate.g + variability.x + drainage - sun_facing * 0.05,
            0.0,
            1.0
        );
        display_temperature = climate.r + variability.y + sun_facing * 1.5;

        if (params.atmosphere_type == 0u) {
            // Forêts-galeries et vallées irriguées le long des fleuves.
            float riparian = riparianCorridor(pos, w, h, variability.z);
            display_humidity = mix(
                display_humidity,
                max(display_humidity, RIPARIAN_HUMIDITY),
                riparian
            );
        }
        soil_context = vec4(
            variability.z,
            variability.w,
            1.0 - smoothstep(0.012, 0.08, slope),
            variability.x / 0.065            // bruit d'écotones, écart-type ~1
        );
    }
    
    // Les mondes sans vie comptent l'altitude depuis la surface moyenne : leurs
    // creux gardent leur altitude négative.
    bool is_dry_world = dry_world(params.atmosphere_type);
    vec3 dry_context = is_dry_world ? dryContext(pos, w, h) : vec3(0.0);
    float land_height = is_dry_world ? relative_height : max(relative_height, 0.0);

    // === STEP 1: Base physique + modulation écologique ===
    vec3 color = biome.rgb;
    vec3 vegetation_color = biome.rgb;
    if (biome_count > 0u && biome_index < biome_count) {
        vegetation_color = biomes[biome_index].color.rgb;
    }

    if (is_water) {
        // Un lac d'eau douce n'a pas de profondeur connue par rapport à sa
        // surface (sa cote est au-dessus de la mer). Vu d'orbite, un lac est
        // plus sombre que les hauts-fonds : on le rend comme une eau d'environ 700 m plutôt qu'avec le
        // turquoise des hauts-fonds côtiers.
        float water_depth = max(-relative_height, 0.0);
        if (is_fresh_lake) {
            water_depth = max(water_depth, FRESHWATER_DISPLAY_DEPTH_M);
        } else if (params.atmosphere_type == 0u) {
            water_depth = smoothedSeaDepth(pos, w, h, water_depth);
        }
        color = planetaryWaterSurface(
            water_depth,
            water.rgb,
            params.atmosphere_type
        );
        if (params.atmosphere_type == 2u) {
            const vec3 LAVA_GLOW = vec3(0.98, 0.44, 0.09);
            color = mix(color, LAVA_GLOW, lavaGlow(surfacePointKm(pos, w, h), water_depth) * 0.85);
        }
    } else if (biome_count > 0u && biome_index < biome_count) {
        if (is_wetland) {
            // Le biome local est celui du plan d'eau : reprendre la couleur
            // moyenne des terres voisines (smoothedBiomeMaterial ignore l'eau).
            float unused_capacity = 0.0;
            vegetation_color = smoothedBiomeMaterial(
                pos, w, h, vegetation_color, 0.5, unused_capacity
            );
        }
        float local_vegetation_capacity = biomeVegetationCapacity(biomes[biome_index]);
        float smoothed_vegetation_capacity = local_vegetation_capacity;
        vec3 land_material = smoothedBiomeMaterial(
            pos,
            w,
            h,
            vegetation_color,
            local_vegetation_capacity,
            smoothed_vegetation_capacity
        );
        // Les cartes rocheuses ont besoin de conserver une partie du matériau
        // local. Le lissage 7x7 seul effaçait les petites coulées, cratères et
        // bassins et donnait un aspect flou aux mondes non-Terran.
        // Correctif « effet arcade » : poids réduits, le grain fin vient
        // désormais du relief (localTerrainDetail) et du mouchetage.
        float local_material_weight = 0.0;
        if (params.atmosphere_type >= 1u && params.atmosphere_type <= 4u) local_material_weight = 0.12;
        land_material = mix(land_material, vegetation_color, local_material_weight);
        color = planetaryLandSurface(
            land_material,
            display_temperature,
            display_humidity,
            land_height,
            smoothed_vegetation_capacity,
            params.atmosphere_type,
            soil_context,
            dry_context
        );
    } else if (params.atmosphere_type == 0u) {
        // Conserver exactement le fallback historique du type par défaut.
        color = mix(
            terranLandHypsometry(max(relative_height, 0.0)),
            biome.rgb,
            0.55
        );
    } else {
        // Même fallback physique pour les autres types si aucun biome n'est
        // disponible : pas de retour au rendu plat par couleur brute.
        color = planetaryLandSurface(
            biome.rgb,
            display_temperature,
            display_humidity,
            land_height,
            1.0,
            params.atmosphere_type,
            soil_context,
            dry_context
        );
    }

    // Sur Terre, les couleurs climatiques sont une couche de couverture. Les
    // roches, les plateaux et les chaînes doivent rester lisibles dessous,
    // comme sur une vue satellite plutôt que sur une carte de biomes.
    if (!is_water && params.atmosphere_type == 0u) {
        float ruggedness = terrainRuggedness(pos, w, h);
        float altitude_exposure = smoothstep(180.0, 2850.0, max(relative_height, 0.0));
        float terrain_visibility = clamp(
            // Lot L13 : la rugosité est désormais physique (m/m) et bien
            // plus sensible ; le poids de la palette rocheuse baisse pour
            // que les collines gardent leurs couleurs de végétation.
            ruggedness * 0.30 + altitude_exposure * 0.40,
            0.0,
            0.86
        );
        color = mix(
            color,
            terranLandHypsometry(max(relative_height, 0.0)),
            terrain_visibility
        );
        float terrain_detail = localTerrainDetail(pos, w, h);
        color = clamp(
            color + vec3(terrain_detail * mix(0.012, 0.19, ruggedness * ruggedness)),
            vec3(0.0),
            vec3(1.0)
        );
    // Renforcer aussi les détails géologiques des types rocheux non-Terran.
    } else if (!is_water && params.atmosphere_type >= 1u && params.atmosphere_type <= 5u) {
        float detail_strength = 0.052;
        if (params.atmosphere_type == 2u) detail_strength = 0.066;
        else if (params.atmosphere_type == 3u) detail_strength = 0.085;
        else if (params.atmosphere_type == 5u) detail_strength = 0.060;
        color = clamp(
            color + vec3(localTerrainDetail(pos, w, h) * detail_strength),
            vec3(0.0),
            vec3(1.0)
        );
    }
    
    if (is_wetland) {
        // Zone humide : sol sombre et saturé d'eau, reflets d'eau libre.
        vec3 marsh_water = planetaryWaterSurface(900.0, water.rgb, params.atmosphere_type);
        color = mix(color * 0.82, marsh_water, 0.30);
    }

    // === STEP 2: Apply subtle, continuous terrain lighting ===
    float shading = calculateTopoShading(pos, w, h);
    
    // Réduire l'intensité du relief sur l'eau
    float effective_strength = params.relief_strength;
    if (is_water) {
        // Ombrage bathymétrique : le modelé du fond reste lisible sur les
        // plateaux et talus, puis s'efface avec la profondeur (la colonne
        // d'eau absorbe la lumière réfléchie par le fond).
        effective_strength *= params.water_relief_factor
            * bathymetricReliefScale(max(-relative_height, 0.0));
    } else if (params.atmosphere_type == 0u) {
        // Les micro-terrasses d'érosion des plaines ne doivent pas devenir des
        // vagues. Le modelé fort est réservé aux collines et chaînes rugueuses.
        float relief_ruggedness = terrainRuggedness(pos, w, h);
        effective_strength *= mix(0.48, 2.65, relief_ruggedness);
    } else if (params.atmosphere_type == 1u) {
        effective_strength *= 1.10;
    } else if (params.atmosphere_type == 2u) {
        effective_strength *= 1.18;
    } else if (params.atmosphere_type == 3u) {
        effective_strength *= 2.4;
    } else if (params.atmosphere_type == 4u) {
        effective_strength *= 1.15;
    } else if (params.atmosphere_type == 5u) {
        effective_strength *= 1.25;
    }
    
    // Une variation additive reste perceptible avec la même intensité sur une
    // forêt sombre, un désert clair ou de la roche grise.
    float relief_light = (shading - 0.5) * 2.0 * effective_strength;
    if (!is_water) {
        // Occlusion ambiante : assombrit doucement vallées et fonds de cratère.
        color *= mix(1.0, ambientOcclusion(pos, w, h), clamp(params.relief_strength * 6.0, 0.0, 1.0));
    }
    if (!is_water && params.atmosphere_type == 0u) {
        // Un mélange multiplicatif conserve les verts/bruns dans l'ombre au
        // lieu de les laver en gris ; un petit terme additif accroche les crêtes.
        color = color * (1.0 + relief_light * 1.45) + vec3(relief_light * 0.28);
        color = clamp(color, vec3(0.0), vec3(1.0));
    } else {
        color = clamp(color + vec3(relief_light), vec3(0.0), vec3(1.0));
    }
    
    // === STEP 3: Rivers use the same surface palette as freshwater lakes ===
    // Une rivière n'est plus mélangée au terrain. À profondeur nulle, elle suit
    // exactement la même palette planétaire et le même relief atténué qu'un lac.
    // Une cellule fait 1 km : une rivière n'en couvre qu'une fraction, un
    // grand fleuve presque toute. La couverture croît avec le débit, de 30 %
    // au seuil d'affichage à 100 % à 40 fois ce seuil : les petites rivières
    // deviennent des filets discrets, pas un réseau de traits noirs.
    if (is_river) {
        vec3 river_color = planetaryWaterSurface(
            FRESHWATER_DISPLAY_DEPTH_M,
            freshwaterSourceColor(params.atmosphere_type),
            params.atmosphere_type
        );
        float river_relief_light = (shading - 0.5) * 2.0
            * params.relief_strength * params.water_relief_factor
            * bathymetricReliefScale(max(-relative_height, 0.0));
        river_color = clamp(river_color + vec3(river_relief_light), vec3(0.0), vec3(1.0));
        if (params.atmosphere_type == 2u) {
            // Chenal de lave en mouvement : la croûte ne tient pas, il luit.
            river_color = mix(river_color, vec3(0.98, 0.44, 0.09), 0.75);
        }
        float threshold = max(params.river_threshold, 1e-3);
        float river_cover = mix(
            0.30,
            1.0,
            smoothstep(log(threshold), log(threshold * 40.0), log(max(flux, threshold)))
        );
        color = mix(color, river_color, river_cover);
    }
    
    // === STEP 4: Land snow/frost from continuous physical conditions ===
    // This is deliberately separate from ice_caps, which remains water-only.
    // Rivers are included: under a permanent snow cover or an ice sheet a
    // river is frozen and buried, so it must not cut blue lines through ice.
    // Les lacs d'eau douce aussi (lot L13) : un lac sur une calotte ou dans
    // un climat où la neige ne fond jamais est gelé et enneigé, pas un trou
    // bleu marine dans la glace (la banquise d'ice_caps ne couvre que la mer).
    if (!is_water || is_fresh_lake) {
        float land_ice = landCryosphereCoverage(
            display_temperature,
            display_humidity,
            max(relative_height, 0.0),
            params.atmosphere_type
        );
        if (is_fresh_lake && (params.atmosphere_type == 0u || params.atmosphere_type == 4u)) {
            // Un lac dont la température moyenne annuelle est sous 0 °C reste
            // gelé et enneigé l'essentiel de l'année (lacs d'altitude, lacs
            // arctiques), même hors de la calotte.
            land_ice = max(land_ice, 1.0 - smoothstep(-4.0, 2.0, climate.r));
        }
        // Une calotte complète couvre entièrement le sol ; la neige partielle
        // garde un peu de terrain visible.
        float land_ice_opacity = smoothstep(0.06, 0.88, land_ice)
            * mix(0.90, 0.98, smoothstep(0.85, 1.0, land_ice));
        color = mix(
            color,
            getCryosphereColor(params.atmosphere_type),
            land_ice_opacity
        );
    }

    // === STEP 5: Water-only sea-ice overlay (highest priority) ===
    // Defensive is_water check prevents a stale or malformed ice texture from
    // ever painting an ice cap over land.
    // ice.a est une concentration continue (0..1) : une banquise compacte
    // couvre entièrement l'eau, une lisière laisse voir la mer au prorata.
    if (has_surface_ice && is_water_cell) {
        // La glace flotte : elle ne reprend pas l'ombrage du fond marin.
        float ice_opacity = smoothstep(0.03, 0.95, ice.a);
        color = mix(color, ice.rgb, ice_opacity);
    }

    if (!is_water && !is_river) {
        color = clamp(color + vec3(landColorDither(pos)), vec3(0.0), vec3(1.0));
    }
    
    // === OUTPUT ===
    imageStore(final_map, pos, vec4(color, 1.0));
}
