#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/climate_common.glslinc"

// ============================================================================
// PRECIPITATION SHADER - Précipitations physiques par cellule (lot L10)
// ============================================================================
// Les précipitations de grande échelle (mm/an) viennent du transport
// d'humidité le long des vents sur la grille grossière (climate_moisture).
// Ce shader les interpole à la résolution fine, ajoute l'effet orographique
// local (versants au vent, ombre pluviométrique, en kilomètres réels),
// l'exposition maritime vue avec la côte fine (ce que les mailles grossières
// ne résolvent pas), une variation régionale discrète et un bruit de
// méso-échelle qui descend jusqu'à la cellule, puis écrit :
//   climate_texture.G  = indice d'humidité 0-1, G = P / (P + 1000 mm)
//                        (250 mm -> 0,20 ; 1000 mm -> 0,50 ; 3000 mm -> 0,75)
//   climate_texture.BA = vent de surface (m/s) en repère image (+x est, +y sud)
//   climate_physics.R  = précipitation annuelle P (mm/an)
//   climate_physics.B  = eau précipitable de la colonne (mm)
//   climate_physics.A  = vitesse verticale de grande échelle (cm/s, > 0 ascendance)
//   precipitation_colored = couleur RGBA8 de l'indice
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// Set 0 (créé par l'orchestrateur).
layout(set = 0, binding = 0, rgba32f) uniform image2D climate_texture;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2D precipitation_colored;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D geo_texture;

// Set 2 : palette (PGPlanetData), seuils exprimés sur l'indice 0-1.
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

// Set 3 : état atmosphérique grossier et champs physiques.
layout(set = 3, binding = 0, rgba32f) uniform readonly image2D coarse_state;
layout(set = 3, binding = 1, rgba32f) uniform readonly image2D coarse_wind;
layout(set = 3, binding = 2, rgba32f) uniform readonly image2D coarse_geo;
layout(set = 3, binding = 3, rgba32f) uniform image2D climate_physics;

layout(push_constant, std430) uniform Params {
    uint seed;
    uint width;
    uint height;
    uint coarse_width;
    uint coarse_height;
    uint atmosphere_type;
    float sea_level;
    float radius_km;
    float accumulation_count;  // nombre d'itérations cumulées dans coarse_state.A
    float variation;           // amplitude relative de la variation régionale
    float mesoscale;           // amplitude (log) du bruit de méso-échelle
    float coast_gain;          // gain (log) de l'exposition maritime fine
} params;

const float PRECIPITATION_INDEX_REFERENCE_MM = 1000.0;
// Écart maximal (log) entre la pluie d'une cellule et celle de sa maille
// grossière. Les facteurs locaux redistribuent la pluie, ils n'en créent pas :
// multipliés entre eux sans borne, ils atteignaient sept fois la moyenne.
const float LOCAL_REDISTRIBUTION_LOG = 0.9;

// ============================================================================
// HASH FUNCTIONS
// ============================================================================

uint hash(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

uint hash2(uint x, uint y) {
    return hash(x ^ hash(y));
}

uint hash3(uint x, uint y, uint z) {
    return hash(x ^ hash(y ^ hash(z)));
}

float rand(uint h) {
    return float(h) / 4294967295.0;
}

// ============================================================================
// GRADIENT NOISE 3D
// ============================================================================

vec3 grad3(uint h) {
    h = h % 12u;
    float u = h < 8u ? 1.0 : 0.0;
    float v = h < 4u ? 1.0 : (h == 12u || h == 14u ? 1.0 : 0.0);
    float a = ((h & 1u) == 0u) ? u : -u;
    float b = ((h & 2u) == 0u) ? v : -v;
    float c = ((h & 4u) == 0u) ? 0.0 : ((h & 8u) == 0u ? 1.0 : -1.0);
    return vec3(a, b, c);
}

float fade(float t) {
    return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

float gradientNoise3D(vec3 p, uint seed_offset) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    
    vec3 u = vec3(fade(f.x), fade(f.y), fade(f.z));
    
    ivec3 ii = ivec3(i) + ivec3(10000);
    uint ix = uint(ii.x) + seed_offset;
    uint iy = uint(ii.y);
    uint iz = uint(ii.z);
    
    uint h000 = hash3(ix, iy, iz);
    uint h100 = hash3(ix + 1u, iy, iz);
    uint h010 = hash3(ix, iy + 1u, iz);
    uint h110 = hash3(ix + 1u, iy + 1u, iz);
    uint h001 = hash3(ix, iy, iz + 1u);
    uint h101 = hash3(ix + 1u, iy, iz + 1u);
    uint h011 = hash3(ix, iy + 1u, iz + 1u);
    uint h111 = hash3(ix + 1u, iy + 1u, iz + 1u);
    
    vec3 g000 = grad3(h000);
    vec3 g100 = grad3(h100);
    vec3 g010 = grad3(h010);
    vec3 g110 = grad3(h110);
    vec3 g001 = grad3(h001);
    vec3 g101 = grad3(h101);
    vec3 g011 = grad3(h011);
    vec3 g111 = grad3(h111);
    
    float n000 = dot(g000, f - vec3(0, 0, 0));
    float n100 = dot(g100, f - vec3(1, 0, 0));
    float n010 = dot(g010, f - vec3(0, 1, 0));
    float n110 = dot(g110, f - vec3(1, 1, 0));
    float n001 = dot(g001, f - vec3(0, 0, 1));
    float n101 = dot(g101, f - vec3(1, 0, 1));
    float n011 = dot(g011, f - vec3(0, 1, 1));
    float n111 = dot(g111, f - vec3(1, 1, 1));
    
    float nx00 = mix(n000, n100, u.x);
    float nx10 = mix(n010, n110, u.x);
    float nx01 = mix(n001, n101, u.x);
    float nx11 = mix(n011, n111, u.x);
    float nxy0 = mix(nx00, nx10, u.y);
    float nxy1 = mix(nx01, nx11, u.y);
    
    return mix(nxy0, nxy1, u.z);
}

// Fractal Brownian Motion - retourne valeur dans [-1, 1]
float fbm(vec3 p, int octaves, float persistence, float lacunarity, uint seed_offset) {
    float value = 0.0;
    float amplitude = 1.0;
    float maxValue = 0.0;
    
    for (int i = 0; i < octaves; i++) {
        value += amplitude * gradientNoise3D(p, seed_offset + uint(i) * 7919u);
        maxValue += amplitude;
        amplitude *= persistence;
        p *= lacunarity;
    }
    
    return value / maxValue;
}

// Ridge Noise - crée des crêtes anguleuses au lieu de formes arrondies
// Utilisé pour briser la rondeur naturelle du fBm
// ============================================================================
// PALETTE COULEURS - Interpolation dynamique depuis SSBO
// ============================================================================
// Les couleurs sont construites depuis les biomes actifs du type de planète
// Interpolation linéaire entre les entrées de la palette

vec4 getPrecipitationColor(float p) {
    // Fallback si palette vide
    if (entry_count == 0u) return vec4(1.0, 0.0, 1.0, 1.0);  // Magenta = erreur
    
    // Sous le premier seuil → couleur du premier seuil
    if (p <= entries[0].threshold) {
        return vec4(entries[0].r, entries[0].g, entries[0].b, 1.0);
    }
    
    // Interpolation continue pour une carte quantitative lisible.
    for (uint i = 0u; i < entry_count - 1u; i++) {
        if (p <= entries[i + 1u].threshold) {
            float span = max(entries[i + 1u].threshold - entries[i].threshold, 0.0001);
            float blend = smoothstep(0.0, 1.0, (p - entries[i].threshold) / span);
            vec3 dry = vec3(entries[i].r, entries[i].g, entries[i].b);
            vec3 wet = vec3(entries[i + 1u].r, entries[i + 1u].g, entries[i + 1u].b);
            return vec4(mix(dry, wet, blend), 1.0);
        }
    }
    
    // Au-dessus du dernier seuil → couleur du dernier seuil
    uint last = entry_count - 1u;
    return vec4(entries[last].r, entries[last].g, entries[last].b, 1.0);
}

// ============================================================================
// MAIN
// ============================================================================

vec2 coarsePos(ivec2 pixel) {
    return (vec2(pixel) + 0.5) * vec2(
        float(params.coarse_width) / float(params.width),
        float(params.coarse_height) / float(params.height)
    ) - vec2(0.5);
}

vec4 bilinear(int which, vec2 pos) {
    int cw = int(params.coarse_width);
    int ch = int(params.coarse_height);
    ivec2 i0 = ivec2(floor(pos));
    vec2 f = pos - vec2(i0);
    int x0 = ((i0.x % cw) + cw) % cw;
    int x1 = (x0 + 1) % cw;
    int y0 = clamp(i0.y, 0, ch - 1);
    int y1 = clamp(i0.y + 1, 0, ch - 1);
    vec4 a, b, c, d;
    if (which == 0) {
        a = imageLoad(coarse_state, ivec2(x0, y0)); b = imageLoad(coarse_state, ivec2(x1, y0));
        c = imageLoad(coarse_state, ivec2(x0, y1)); d = imageLoad(coarse_state, ivec2(x1, y1));
    } else if (which == 1) {
        a = imageLoad(coarse_wind, ivec2(x0, y0)); b = imageLoad(coarse_wind, ivec2(x1, y0));
        c = imageLoad(coarse_wind, ivec2(x0, y1)); d = imageLoad(coarse_wind, ivec2(x1, y1));
    } else {
        a = imageLoad(coarse_geo, ivec2(x0, y0)); b = imageLoad(coarse_geo, ivec2(x1, y0));
        c = imageLoad(coarse_geo, ivec2(x0, y1)); d = imageLoad(coarse_geo, ivec2(x1, y1));
    }
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

// B-spline cubique de l'état grossier : la pluie accumulée d'une cellule
// grossière est une moyenne de bloc ; l'interpolation bilinéaire en ferait des
// marches visibles au pied des falaises côtières, la B-spline la lisse (C2).
vec4 bsplineState(vec2 pos) {
    int cw = int(params.coarse_width);
    int ch = int(params.coarse_height);
    ivec2 i0 = ivec2(floor(pos));
    vec2 f = pos - vec2(i0);
    vec2 f2 = f * f;
    vec2 f3 = f2 * f;
    vec2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
    vec2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    vec2 w2 = (1.0 + 3.0 * f + 3.0 * f2 - 3.0 * f3) / 6.0;
    vec2 w3 = f3 / 6.0;
    float wx[4] = float[4](w0.x, w1.x, w2.x, w3.x);
    float wy[4] = float[4](w0.y, w1.y, w2.y, w3.y);
    vec4 sum = vec4(0.0);
    for (int j = 0; j < 4; j++) {
        int y = clamp(i0.y - 1 + j, 0, ch - 1);
        for (int i = 0; i < 4; i++) {
            int x = (((i0.x - 1 + i) % cw) + cw) % cw;
            sum += imageLoad(coarse_state, ivec2(x, y)) * (wx[i] * wy[j]);
        }
    }
    return sum;
}

// Cellule à `distance_km` de `pixel` dans la direction (est, nord) `dir`.
ivec2 cellAlong(ivec2 pixel, vec2 dir, float distance_km) {
    vec3 n = pg_cell_unit_vector(pixel, params.width, params.height);
    vec3 d = pg_east_at(n) * dir.x + pg_north_at(n) * dir.y;
    float angle = distance_km / max(params.radius_km, 1.0);
    vec3 v = n * cos(angle) + d * sin(angle);
    vec2 pos = pg_unit_vector_to_pos(v, params.width, params.height);
    return pg_wrap_cell(ivec2(floor(pos)), params.width, params.height);
}

float surfaceAt(ivec2 pixel) {
    return max(imageLoad(geo_texture, pixel).r - params.sea_level, 0.0);
}

// Cellule fine à `distance_ref_km` (kilomètres de la planète de référence,
// comme les longueurs de transport atmosphérique) dans la direction `dir`.
vec3 alongRef(vec3 n, vec3 dir_world, float distance_ref_km) {
    float angle = distance_ref_km / PGC_ATMOSPHERE_REFERENCE_RADIUS_KM;
    return n * cos(angle) + dir_world * sin(angle);
}

float fineOcean(vec3 v) {
    vec2 pos = pg_unit_vector_to_pos(v, params.width, params.height);
    ivec2 cell = pg_wrap_cell(ivec2(floor(pos)), params.width, params.height);
    return imageLoad(geo_texture, cell).r <= params.sea_level ? 1.0 : 0.0;
}

float coarseOcean(vec3 v) {
    vec2 pos = pg_unit_vector_to_pos(v, params.coarse_width, params.coarse_height) - vec2(0.5);
    return clamp(bilinear(2, pos).g, 0.0, 1.0);
}

// Exposition maritime à l'échelle sous-maille : part d'océan vue en amont
// (sur 0 à 3 mailles grossières, poids décroissant) avec la côte fine, moins
// la même grandeur vue par la grille grossière. Positive sur une façade
// exposée au vent de mer, négative derrière un cap ou au fond d'une baie
// abritée. La grille grossière porte déjà la continentalité de grande
// échelle : ce terme n'ajoute que le détail que ses mailles ne voient pas.
float maritimeExposureAnomaly(vec3 n, vec2 wind_en, float coarse_cell_ref_km) {
    vec3 east = pg_east_at(n);
    vec3 north = pg_north_at(n);
    float speed = length(wind_en);
    float directional = smoothstep(0.5, 3.0, speed);
    vec3 upwind = speed > 1e-3 ? -(east * wind_en.x + north * wind_en.y) / speed : east;
    const float UPWIND_STEPS[6] = float[6](0.15, 0.35, 0.6, 1.0, 1.6, 2.5);
    float fine_up = 0.0;
    float coarse_up = 0.0;
    float weight_sum = 0.0;
    for (int k = 0; k < 6; k++) {
        float d = UPWIND_STEPS[k] * coarse_cell_ref_km;
        float weight = exp(-UPWIND_STEPS[k]);
        vec3 v = alongRef(n, upwind, d);
        fine_up += fineOcean(v) * weight;
        coarse_up += coarseOcean(v) * weight;
        weight_sum += weight;
    }
    fine_up /= weight_sum;
    coarse_up /= weight_sum;
    // Anneau isotrope (brises de mer, vents variables) à une demi-maille.
    float fine_ring = 0.0;
    float coarse_ring = 0.0;
    for (int k = 0; k < 6; k++) {
        float a = float(k) * (PG_TAU / 6.0);
        vec3 d = east * cos(a) + north * sin(a);
        vec3 v = alongRef(n, d, 0.5 * coarse_cell_ref_km);
        fine_ring += fineOcean(v);
        coarse_ring += coarseOcean(v);
    }
    fine_ring /= 6.0;
    coarse_ring /= 6.0;
    return mix(fine_ring - coarse_ring, 0.7 * (fine_up - coarse_up) + 0.3 * (fine_ring - coarse_ring), directional);
}

// Bruit fractal de méso-échelle avec déformation de domaine : lignes de
// grains, bandes de convection, effets locaux non résolus. Octaves de
// `base_ref_km` (km de référence) jusqu'à deux cellules fines ; les octaves
// plus fines que la cellule sont atténuées (pas de crénelage). Moyenne nulle.
float mesoscaleNoise(vec3 n, float base_ref_km, float cell_ref_km) {
    vec3 p = pg_noise_rotate(n) * PGC_ATMOSPHERE_REFERENCE_RADIUS_KM;
    vec3 warp = vec3(
        gradientNoise3D(p / (base_ref_km * 1.7), params.seed + 3100u),
        gradientNoise3D(p / (base_ref_km * 1.7) + vec3(31.4, 7.1, 2.7), params.seed + 3200u),
        gradientNoise3D(p / (base_ref_km * 1.7) + vec3(-5.3, 19.9, 11.1), params.seed + 3300u));
    p += warp * base_ref_km * 0.9;
    float value = 0.0;
    float norm = 0.0;
    float amplitude = 1.0;
    float wavelength = base_ref_km;
    for (int i = 0; i < 8; i++) {
        // Atténue les octaves sous deux cellules fines.
        float resolved = smoothstep(1.5 * cell_ref_km, 3.0 * cell_ref_km, wavelength);
        if (resolved <= 0.0) {
            break;
        }
        value += amplitude * resolved * gradientNoise3D(p / wavelength, params.seed + 4000u + uint(i) * 7919u);
        norm += amplitude;
        amplitude *= 0.6;
        wavelength *= 0.5;
    }
    // Le bruit de gradient vaut environ ±0,5 : normalisé vers ±1.
    return norm > 0.0 ? 2.0 * value / norm : 0.0;
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }
    vec4 climate = imageLoad(climate_texture, pixel);
    vec4 physics = imageLoad(climate_physics, pixel);

    // Sans atmosphère (3) ou stérile (5) : ni pluie ni vent.
    if (params.atmosphere_type == 3u || params.atmosphere_type == 5u) {
        imageStore(climate_texture, pixel, vec4(climate.r, 0.0, 0.0, 0.0));
        imageStore(climate_physics, pixel, vec4(0.0, physics.g, 0.0, 0.0));
        imageStore(precipitation_colored, pixel, getPrecipitationColor(0.0));
        return;
    }

    vec2 cpos = coarsePos(pixel);
    vec4 state = bsplineState(cpos);
    vec4 wind = bilinear(1, cpos);
    float coarse_surface = bilinear(2, cpos).r;
    float precipitation = max(state.a / max(params.accumulation_count, 1.0), 0.0) * 365.25;
    float regional_precipitation = precipitation;

    // --- Orographie locale (km réels) -------------------------------------
    // La grille grossière porte déjà le relief moyen ; on ne redistribue ici
    // que l'écart de la cellule à la moyenne de son bloc et la pente au vent.
    float surface = surfaceAt(pixel);
    float speed = length(wind.rg);
    float orographic = 1.0;
    if (speed > 0.05) {
        vec2 dir = wind.rg / speed;
        // Noyaux continus le long du vent (pas de point unique) : la pente au
        // vent est une moyenne pondérée sur 1-8 km, l'abri une moyenne douce
        // des reliefs situés 6-36 km en amont. Évite les marches de pluie
        // quand un échantillon franchit une côte ou une crête.
        float near_sum = 0.0;
        float near_weight = 0.0;
        for (int k = 1; k <= 8; k++) {
            float weight = 1.0 - float(k - 1) / 8.0;
            near_sum += surfaceAt(cellAlong(pixel, -dir, float(k))) * weight;
            near_weight += weight;
        }
        float upwind_near = near_sum / near_weight;
        float far_sum = 0.0;
        float far_weight = 0.0;
        for (int k = 0; k < 7; k++) {
            float height = surfaceAt(cellAlong(pixel, -dir, 6.0 + float(k) * 5.0));
            float weight = 1.0 + height / 1000.0;
            far_sum += height * weight;
            far_weight += weight;
        }
        float upwind_far = far_sum / far_weight;
        float windward = clamp((surface - upwind_near) / 600.0, -1.0, 1.0);
        float shadow = smoothstep(150.0, 1800.0, upwind_far - surface);
        orographic = (1.0 + 0.35 * windward) * (1.0 - 0.35 * shadow);
    }
    orographic *= exp(clamp((surface - coarse_surface) / 2500.0, -0.5, 0.5));
    precipitation *= clamp(orographic, 0.35, 2.2);

    // --- Exposition maritime sous-maille (côtes fines) --------------------
    vec3 n = pg_cell_unit_vector(pixel, params.width, params.height);
    float coarse_cell_ref_km = PG_TAU * PGC_ATMOSPHERE_REFERENCE_RADIUS_KM / float(params.coarse_width);
    float cell_ref_km = PG_TAU * PGC_ATMOSPHERE_REFERENCE_RADIUS_KM / float(params.width);
    float exposure = maritimeExposureAnomaly(n, wind.rg, coarse_cell_ref_km);
    precipitation *= exp(clamp(exposure * params.coast_gain, -0.6, 0.6));

    // --- Variation régionale discrète (échelles atmosphériques de référence)
    vec3 p = pg_noise_rotate(n) * PGC_ATMOSPHERE_REFERENCE_RADIUS_KM;
    float variation = fbm(p / 900.0, 3, 0.5, 2.0, params.seed + 1000u) * 0.7
        + fbm(p / 250.0, 2, 0.5, 2.0, params.seed + 2000u) * 0.3;
    precipitation *= exp(variation * params.variation * 2.0);

    // --- Méso-échelle : détail jusqu'à la cellule, limites dentelées -------
    precipitation *= exp(mesoscaleNoise(n, 1.2 * coarse_cell_ref_km, cell_ref_km) * params.mesoscale);
    if (regional_precipitation > 0.0) {
        float departure = log(max(precipitation / regional_precipitation, 1e-6));
        precipitation = regional_precipitation
            * exp(LOCAL_REDISTRIBUTION_LOG * tanh(departure / LOCAL_REDISTRIBUTION_LOG));
    }
    precipitation = max(precipitation, 0.0);

    float index = precipitation / (precipitation + PRECIPITATION_INDEX_REFERENCE_MM);
    // Repère image : +x = est, +y = sud.
    vec2 wind_image = vec2(wind.r, -wind.g);
    imageStore(climate_texture, pixel, vec4(climate.r, index, wind_image));
    imageStore(climate_physics, pixel, vec4(precipitation, physics.g, state.r, wind.b));
    imageStore(precipitation_colored, pixel, getPrecipitationColor(index));
}
