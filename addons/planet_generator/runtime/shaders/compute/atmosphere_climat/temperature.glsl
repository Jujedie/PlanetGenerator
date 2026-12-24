#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/dry_geology.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/climate_common.glslinc"

// ============================================================================
// TEMPERATURE SHADER - Température physique par cellule (lot L10)
// ============================================================================
// Température annuelle moyenne de l'air en surface :
//   profil zonal du bilan d'énergie (PGClimateModel : insolation, obliquité,
//   rotation, effet de serre, rétroaction glace-albédo)
//   + gradient adiabatique (-6,5 °C/km au-dessus de la surface libre)
//   + anomalie régionale discrète (± 1,5 °C, bruit sur la sphère en km).
// Demi-amplitude du cycle saisonnier : réponse d'une couche de capacité
// thermique océanique ou continentale au forçage solaire saisonnier,
// mélangée selon l'indice maritime transporté par les vents (grille grossière).
//
// Sorties :
//   climate_texture.R  = température annuelle (°C), G/B/A remplis ensuite
//   climate_physics.G  = demi-amplitude saisonnière (°C) : mois le plus chaud
//                        = R + G, mois le plus froid = R - G
//   temperature_colored = couleur RGBA8 (palette PGPlanetData)
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// Set 0 (créé par l'orchestrateur) : géographie, climat, couleur.
layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba32f) uniform writeonly image2D climate_texture;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D temperature_colored;

struct ZonalBand {
    float temperature;
    float seasonal_forcing;
    float albedo;
    float _pad;
};

// Set 1 : profil zonal du bilan d'énergie.
layout(set = 1, binding = 0, std430) readonly buffer ZonalProfile {
    uint band_count;
    float olr_b;
    float hadley_deg;
    float ferrel_deg;
    ZonalBand bands[];
};

// Set 2 : palette de couleurs (PGPlanetData), 16 octets par entrée.
struct PaletteEntry {
    float threshold;
    float r;
    float g;
    float b;
};

layout(set = 2, binding = 0, std430) readonly buffer ColorPalette {
    uint entry_count;
    uint _pad1;
    uint _pad2;
    uint _pad3;
    PaletteEntry entries[];
};

// Set 3 : état atmosphérique grossier (R = q, G = indice maritime) et champs
// physiques de sortie.
layout(set = 3, binding = 0, rgba32f) uniform readonly image2D coarse_state;
layout(set = 3, binding = 1, rgba32f) uniform image2D climate_physics;
// Vent grossier : A = anomalie thermique des courants océaniques (°C).
layout(set = 3, binding = 2, rgba32f) uniform readonly image2D coarse_wind;

layout(push_constant, std430) uniform Params {
    uint seed;
    uint width;
    uint height;
    uint coarse_width;
    uint coarse_height;
    uint atmosphere_type;
    float sea_level;
    float radius_km;
    float temperature_offset;   // décalage global (°C) appliqué au profil zonal
    float heat_capacity_land;   // J/m²/K
    float heat_capacity_ocean;  // J/m²/K
    float anomaly_amplitude;    // °C
} params;

// ============================================================================
// FONCTIONS UTILITAIRES - Hash et Bruit
// ============================================================================

uint hash(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

float rand(uint h) {
    return float(h) / 4294967295.0;
}

vec3 grad3(uint h) {
    uint idx = h & 15u;
    float u = idx < 8u ? 1.0 : -1.0;
    float v = (idx & 4u) != 0u ? 1.0 : -1.0;
    float w = (idx & 2u) != 0u ? 1.0 : -1.0;
    return vec3(u, v, w);
}

float fade(float t) {
    return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

// Value Noise 3D
float valueNoise3D(vec3 p, uint seed_offset) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    vec3 u = vec3(fade(f.x), fade(f.y), fade(f.z));
    
    const float BIG_OFFSET = 10000.0;
    ivec3 ii = ivec3(i + BIG_OFFSET);
    uint ix = uint(ii.x) + seed_offset;
    uint iy = uint(ii.y);
    uint iz = uint(ii.z);
    
    float c000 = rand(hash(ix ^ hash(iy ^ hash(iz))));
    float c100 = rand(hash((ix+1u) ^ hash(iy ^ hash(iz))));
    float c010 = rand(hash(ix ^ hash((iy+1u) ^ hash(iz))));
    float c110 = rand(hash((ix+1u) ^ hash((iy+1u) ^ hash(iz))));
    float c001 = rand(hash(ix ^ hash(iy ^ hash(iz+1u))));
    float c101 = rand(hash((ix+1u) ^ hash(iy ^ hash(iz+1u))));
    float c011 = rand(hash(ix ^ hash((iy+1u) ^ hash(iz+1u))));
    float c111 = rand(hash((ix+1u) ^ hash((iy+1u) ^ hash(iz+1u))));
    
    float x00 = mix(c000, c100, u.x);
    float x10 = mix(c010, c110, u.x);
    float x01 = mix(c001, c101, u.x);
    float x11 = mix(c011, c111, u.x);
    
    float xy0 = mix(x00, x10, u.y);
    float xy1 = mix(x01, x11, u.y);
    
    return mix(xy0, xy1, u.z) * 2.0 - 1.0;
}

// fBm classique
float fbm(vec3 p, int octaves, float gain, float lacunarity, uint seed_offset) {
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;
    float maxValue = 0.0;
    
    for (int i = 0; i < octaves; i++) {
        value += amplitude * valueNoise3D(p * frequency, seed_offset + uint(i) * 1000u);
        maxValue += amplitude;
        amplitude *= gain;
        frequency *= lacunarity;
    }
    
    return value / maxValue;
}

// ============================================================================
// PALETTE DE COULEURS TEMPÉRATURE (Dynamique via SSBO)
// Interpolation linéaire entre les entrées de la palette
// Construite depuis les biomes actifs du type de planète courant
// ============================================================================

vec4 getTemperatureColor(float temp) {
    // Fallback si palette vide
    if (entry_count == 0u) return vec4(1.0, 0.0, 1.0, 1.0);  // Magenta = erreur
    
    // Sous le premier seuil → couleur du premier seuil
    if (temp <= entries[0].threshold) {
        return vec4(entries[0].r, entries[0].g, entries[0].b, 1.0);
    }
    
    // Interpolation continue : évite les bandes de couleur par paliers.
    for (uint i = 0u; i < entry_count - 1u; i++) {
        if (temp <= entries[i + 1u].threshold) {
            float span = max(entries[i + 1u].threshold - entries[i].threshold, 0.0001);
            float blend = smoothstep(0.0, 1.0, (temp - entries[i].threshold) / span);
            vec3 cold = vec3(entries[i].r, entries[i].g, entries[i].b);
            vec3 warm = vec3(entries[i + 1u].r, entries[i + 1u].g, entries[i + 1u].b);
            return vec4(mix(cold, warm, blend), 1.0);
        }
    }
    
    // Au-dessus du dernier seuil → couleur du dernier seuil
    uint last = entry_count - 1u;
    return vec4(entries[last].r, entries[last].g, entries[last].b, 1.0);
}

// ============================================================================
// MAIN
// ============================================================================

vec4 coarseBilinear(ivec2 pixel, bool wind) {
    vec2 pos = (vec2(pixel) + 0.5) * vec2(
        float(params.coarse_width) / float(params.width),
        float(params.coarse_height) / float(params.height)
    ) - vec2(0.5);
    int cw = int(params.coarse_width);
    int ch = int(params.coarse_height);
    ivec2 i0 = ivec2(floor(pos));
    vec2 f = pos - vec2(i0);
    int x0 = ((i0.x % cw) + cw) % cw;
    int x1 = (x0 + 1) % cw;
    int y0 = clamp(i0.y, 0, ch - 1);
    int y1 = clamp(i0.y + 1, 0, ch - 1);
    vec4 a, b, c, d;
    if (wind) {
        a = imageLoad(coarse_wind, ivec2(x0, y0)); b = imageLoad(coarse_wind, ivec2(x1, y0));
        c = imageLoad(coarse_wind, ivec2(x0, y1)); d = imageLoad(coarse_wind, ivec2(x1, y1));
    } else {
        a = imageLoad(coarse_state, ivec2(x0, y0)); b = imageLoad(coarse_state, ivec2(x1, y0));
        c = imageLoad(coarse_state, ivec2(x0, y1)); d = imageLoad(coarse_state, ivec2(x1, y1));
    }
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);
    float height = geo.r;
    // Sans air ni mer, l'altitude ne refroidit pas et rien n'est immergé.
    bool dry = dry_world(params.atmosphere_type);
    bool is_below_sea = !dry && height < params.sea_level;
    float altitude = dry ? 0.0 : max(height - params.sea_level, 0.0);

    // Profil zonal (bandes d'aire égale, interpolation linéaire en sin(lat)).
    float sin_lat = pg_cell_sin_latitude(pixel, params.width, params.height);
    float band_pos = pgc_band_position(sin_lat, band_count);
    uint i0 = uint(floor(band_pos));
    uint i1 = min(i0 + 1u, band_count - 1u);
    float f = band_pos - float(i0);
    float zonal_temp = mix(bands[i0].temperature, bands[i1].temperature, f);
    float forcing = mix(bands[i0].seasonal_forcing, bands[i1].seasonal_forcing, f);

    // Anomalie régionale discrète : deux échelles, en kilomètres réels
    // (~1500 et ~400 km), identique quelle que soit la résolution.
    // Échelles atmosphériques de référence (voir climate_common.glslinc).
    vec3 p_km = pg_noise_rotate(pg_cell_unit_vector(pixel, params.width, params.height)) * PGC_ATMOSPHERE_REFERENCE_RADIUS_KM;
    float regional = fbm(p_km / 1500.0, 3, 0.5, 2.0, params.seed + 11003u) * 0.7
        + fbm(p_km / 400.0, 2, 0.5, 2.0, params.seed + 17011u) * 0.3;
    float anomaly = regional * params.anomaly_amplitude * 2.0;

    float temp = zonal_temp + params.temperature_offset
        + PGC_LAPSE_RATE * altitude
        + anomaly
        + coarseBilinear(pixel, true).a;
    if (dry && (dry_units(geo.b) & DRY_COLD_TRAP) != 0u) {
        // Ombre permanente : 40 à 100 K sur la Lune comme sur Mercure.
        temp = min(temp, -190.0);
    }
    if (params.atmosphere_type == 5u) {
        // Calottes de type martien : au-delà de 75 à 80 degrés, le givre de la
        // nuit polaire (CO2 et eau) réfléchit le soleil le reste de l'année.
        float polar = smoothstep(0.955, 0.985, abs(sin_lat) + 0.012 * regional);
        temp -= 25.0 * polar * (1.0 - smoothstep(-55.0, -40.0, temp));
    }
    temp = clamp(temp, -200.0, 550.0);

    // Cycle saisonnier : océan (couche de mélange) ou continent, mélangés
    // selon l'air maritime apporté par les vents.
    float maritime = clamp(coarseBilinear(pixel, false).g, 0.0, 1.0);
    float amp_ocean = pgc_seasonal_half_amplitude(forcing, params.heat_capacity_ocean, olr_b);
    float amp_land = pgc_seasonal_half_amplitude(forcing, params.heat_capacity_land, olr_b);
    float seasonal = is_below_sea ? amp_ocean : mix(amp_land, amp_ocean, maritime * maritime);

    imageStore(climate_texture, pixel, vec4(temp, 0.0, 0.0, 0.0));
    imageStore(climate_physics, pixel, vec4(0.0, seasonal, 0.0, 0.0));
    imageStore(temperature_colored, pixel, getTemperatureColor(temp));
}
