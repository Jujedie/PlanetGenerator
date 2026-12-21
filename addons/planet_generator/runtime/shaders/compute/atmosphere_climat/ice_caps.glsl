#[compute]
#version 450

// ============================================================================
// SEA-ICE SHADER - Étape 3.4 : banquise et plate-forme de glace
// ============================================================================
// Toute cellule d'eau reste de l'eau ; ce shader décide seulement de son état
// de surface : eau libre, banquise (concentration continue) ou glace côtière
// soudée au rivage (glace de rive et plate-forme glaciaire).
//
// Tout est exprimé en kilomètres et non en pixels : la concentration dépend
// de la température et de la distance réelle à la côte, et les motifs de bruit
// ont des tailles physiques (centaines de km pour la lisière, quelques km pour
// la texture). Une même planète garde donc la même banquise à toute
// résolution, et aucune « plaque » ne devient visible à l'échelle planétaire.
//
// Géométrie : projection cylindrique équivalente de Lambert du contrat de
// grille (sin(latitude) linéaire en y), cellule d'aire 4πR²/(w·h).
//
// Entrées :
// - climate_texture (R = température annuelle moyenne, °C)
// - water_colored (A > 0 pour les surfaces liquides ou gelées)
//
// Sortie :
// - ice_caps_texture : RGBA8 (couleur de la glace, A = concentration 0..1)
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === BINDINGS ===

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D climate_texture;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D ice_caps_texture;
layout(set = 0, binding = 3, rgba8) uniform readonly image2D water_colored;

// Uniform Buffer
layout(set = 1, binding = 0, std140) uniform IceParams {
    uint seed;
    uint width;
    uint height;
    float ice_probability;  // Réglage de l'étendue (0.9 = référence)
    uint atmosphere_type;
    float sea_level;        // Niveau de la mer (m)
    float planet_radius_km; // Rayon planétaire (km)
    float padding3;
} params;

const float PI = 3.14159265359;
const float TAU = 6.28318530718;

// ============================================================================
// FONCTIONS UTILITAIRES - Hash déterministe
// ============================================================================

uint hash(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

uint hash2D(uint x, uint y, uint seed) {
    return hash(x ^ hash(y ^ hash(seed)));
}

float rand(uint h) {
    return float(h) / 4294967295.0;
}

// ============================================================================
// FONCTIONS FBM - Bruit cohérent pour glace naturelle
// ============================================================================

// Value Noise 3D
float valueNoise3D(vec3 p, uint seed_offset) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    
    vec3 u = f * f * (3.0 - 2.0 * f);
    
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

// FBM multi-octaves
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
// GÉOMÉTRIE SPHÉRIQUE (contrat de grille, Lambert équivalente)
// ============================================================================

float sinLatitudeOfRow(float y) {
    return clamp(1.0 - 2.0 * (y + 0.5) / float(params.height), -1.0, 1.0);
}

// Vecteur unitaire du centre de la cellule.
vec3 unitSphere(ivec2 pixel) {
    float lon = ((float(pixel.x) + 0.5) / float(params.width)) * TAU - PI;
    float s = sinLatitudeOfRow(float(pixel.y));
    float c = sqrt(max(1.0 - s * s, 0.0));
    return vec3(c * cos(lon), s, c * sin(lon));
}

float radiusKm() {
    return max(params.planet_radius_km, 1.0);
}

ivec2 wrappedPixel(ivec2 pixel) {
    int w = int(params.width);
    int h = int(params.height);
    int wrapped_x = ((pixel.x % w) + w) % w;
    return ivec2(wrapped_x, clamp(pixel.y, 0, h - 1));
}

// Cellule atteinte en parcourant `distance_km` le long d'un grand cercle,
// dans la direction `bearing` (0 = est, PI/2 = nord). Le calcul se fait sur
// la sphère, il reste donc exact près des pôles et à travers eux.
ivec2 cellAtDistance(ivec2 pixel, float distance_km, float bearing) {
    float lon = ((float(pixel.x) + 0.5) / float(params.width)) * TAU - PI;
    float s = sinLatitudeOfRow(float(pixel.y));
    float c = sqrt(max(1.0 - s * s, 0.0));
    vec3 n = vec3(c * cos(lon), s, c * sin(lon));
    vec3 east = vec3(-sin(lon), 0.0, cos(lon));
    vec3 north = vec3(-s * cos(lon), c, -s * sin(lon));
    float angle = distance_km / radiusKm();
    vec3 v = n * cos(angle) + (east * cos(bearing) + north * sin(bearing)) * sin(angle);
    float v_lon = atan(v.z, v.x);
    float x = (v_lon + PI) / TAU * float(params.width) - 0.5;
    float y = (1.0 - clamp(v.y, -1.0, 1.0)) * 0.5 * float(params.height) - 0.5;
    return wrappedPixel(ivec2(int(round(x)), int(round(y))));
}

bool isLand(ivec2 pixel) {
    return imageLoad(water_colored, pixel).a <= 0.0;
}

// Température lissée sur un disque d'environ 25 km : enlève le bruit d'une
// seule cellule sans dépendre de la résolution.
float smoothedTemperature(ivec2 pixel) {
    float sum = imageLoad(climate_texture, pixel).r * 2.0;
    float weight = 2.0;
    for (int i = 0; i < 6; i++) {
        float a = float(i) * (TAU / 6.0);
        sum += imageLoad(climate_texture, cellAtDistance(pixel, 25.0, a)).r;
        weight += 1.0;
    }
    return sum / weight;
}

// Distance approximative à la côte la plus proche (km), par anneaux
// d'échantillonnage à rayons physiques. Au-delà du dernier anneau, la côte est
// considérée lointaine.
const int RING_COUNT = 5;
const float RING_KM[5] = float[5](6.0, 18.0, 45.0, 110.0, 260.0);
const int DIRECTIONS = 12;

float coastDistanceKm(ivec2 pixel, out float land_fraction_near) {
    land_fraction_near = 0.0;
    for (int r = 0; r < RING_COUNT; r++) {
        float hits = 0.0;
        for (int d = 0; d < DIRECTIONS; d++) {
            float a = (float(d) + 0.5 * float(r & 1)) * (TAU / float(DIRECTIONS));
            if (isLand(cellAtDistance(pixel, RING_KM[r], a))) {
                hits += 1.0;
            }
        }
        if (hits > 0.0) {
            land_fraction_near = hits / float(DIRECTIONS);
            float inner = r == 0 ? 0.0 : RING_KM[r - 1];
            // Plus la côte occupe l'anneau, plus elle est proche de son bord
            // intérieur.
            return mix(RING_KM[r], inner, clamp(land_fraction_near * 2.0, 0.0, 1.0));
        }
    }
    return 1.0e6;
}

// ============================================================================
// PHYSIQUE SIMPLIFIÉE DE LA BANQUISE
// ============================================================================
// Le champ climatique est une température annuelle moyenne de l'air. Sur
// Terre, la lisière de la banquise d'hiver suit à peu près l'isotherme annuelle
// de -1 à -2 °C et la banquise pérenne compacte apparaît vers -12 à -15 °C.

// Températures (°C) d'apparition et de banquise compacte selon le monde.
// Les mers volcaniques sont du magma : elles ne gèlent jamais en banquise.
vec2 freezeRange() {
    if (params.atmosphere_type == 1u) return vec2(-38.0, -55.0); // condensats toxiques
    if (params.atmosphere_type == 3u) return vec2(-112.0, -155.0);
    if (params.atmosphere_type == 5u) return vec2(-38.0, -60.0);
    return vec2(-2.0, -11.0); // eau Terran ou monde mort
}

void seaIcePalette(out vec3 young_ice, out vec3 old_ice, out vec3 shelf_ice) {
    // Blanc et bleu glacier : glace jeune plus grise et translucide, banquise
    // pluriannuelle blanc bleuté, plate-forme glaciaire presque blanche.
    young_ice = vec3(0.66, 0.78, 0.84);
    old_ice = vec3(0.82, 0.89, 0.94);
    shelf_ice = vec3(0.93, 0.96, 0.98);
    if (params.atmosphere_type == 1u) {
        young_ice = vec3(0.60, 0.70, 0.55);
        old_ice = vec3(0.80, 0.87, 0.74);
        shelf_ice = vec3(0.86, 0.91, 0.80);
    } else if (params.atmosphere_type == 3u) {
        young_ice = vec3(0.62, 0.71, 0.76);
        old_ice = vec3(0.80, 0.86, 0.89);
        shelf_ice = vec3(0.87, 0.91, 0.93);
    } else if (params.atmosphere_type == 4u) {
        young_ice = vec3(0.56, 0.61, 0.58);
        old_ice = vec3(0.75, 0.78, 0.73);
        shelf_ice = vec3(0.82, 0.84, 0.80);
    } else if (params.atmosphere_type == 5u) {
        young_ice = vec3(0.66, 0.67, 0.66);
        old_ice = vec3(0.84, 0.85, 0.84);
        shelf_ice = vec3(0.90, 0.90, 0.89);
    }
}

// ============================================================================
// MAIN
// ============================================================================

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    const vec4 NO_ICE = vec4(0.0);

    // La banquise ne déborde jamais sur la terre.
    if (isLand(pixel) || params.atmosphere_type == 2u) {
        imageStore(ice_caps_texture, pixel, NO_ICE);
        return;
    }

    float probability = clamp(params.ice_probability, 0.0, 1.0);
    if (probability <= 0.001) {
        imageStore(ice_caps_texture, pixel, NO_ICE);
        return;
    }

    vec2 range = freezeRange();
    float temperature = smoothedTemperature(pixel);
    // Coupe rapide : mer nettement trop chaude pour toute glace, même avec la
    // marge des variations régionales et du réglage d'étendue.
    if (temperature > range.x + 9.0) {
        imageStore(ice_caps_texture, pixel, NO_ICE);
        return;
    }

    // --- Variations régionales de la lisière, à échelle physique ---
    // Fréquences en 1/km appliquées à la position sur la sphère (km).
    vec3 p_km = unitSphere(pixel) * radiusKm();
    uint s = params.seed;
    float warp = fbm(p_km / 900.0, 3, 0.5, 2.0, s + 17011u);
    vec3 q = p_km + vec3(warp) * 180.0;
    float regional = fbm(q / 420.0, 4, 0.5, 2.0, s + 99991u);   // lobes ~400 km
    float local_var = fbm(q / 70.0, 3, 0.5, 2.0, s + 130003u);  // ~70 km

    // Réglage d'étendue : 0.9 (défaut) ne déplace rien, 1.0 étend la glace
    // d'environ 2 °C, 0.5 la recule d'environ 8 °C.
    float extent_shift = (probability - 0.9) * 20.0;
    float effective_temperature = temperature
        - extent_shift
        + regional * 2.5
        + local_var * 0.8;

    // Concentration thermique continue entre la lisière et le pack compact.
    float thermal = 1.0 - smoothstep(range.y, range.x, effective_temperature);

    // --- Effet de la côte (km) ---
    float land_near;
    float coast_km = coastDistanceKm(pixel, land_near);
    // Glace de rive soudée à la côte : renforce la concentration dans les
    // 50 à 100 premiers kilomètres des mers déjà froides.
    float fast_ice = exp(-coast_km / 60.0) * smoothstep(0.05, 0.45, thermal);
    // Plate-forme glaciaire : prolongement flottant d'une calotte continentale,
    // seulement le long de côtes très froides.
    float shelf_cold = 1.0 - smoothstep(range.y - 6.0, range.y + 2.0, temperature);
    float shelf = shelf_cold * (1.0 - smoothstep(20.0, 90.0, coast_km));

    float concentration = clamp(thermal + fast_ice * 0.35, 0.0, 1.0);
    concentration = max(concentration, shelf);
    // Sous le réglage de référence, la concentration elle-même diminue aussi.
    concentration *= clamp(probability / 0.9, 0.0, 1.0);

    // --- Texture fine à échelle kilométrique (chenaux, glace jeune) ---
    // Les chenaux mesurent quelques km : ils n'apparaissent qu'aux résolutions
    // où une cellule est plus petite qu'eux, jamais comme un motif global.
    float leads_noise = fbm(q / 12.0, 3, 0.5, 2.0, s + 210011u);
    float lead = 1.0 - smoothstep(0.02, 0.09, abs(leads_noise));
    float pack_interior = smoothstep(0.55, 0.95, concentration) * (1.0 - shelf);
    concentration *= 1.0 - lead * 0.22 * pack_interior;

    // Zone marginale : glace morcelée en plaques d'une vingtaine de km au plus.
    // L'échelle physique garantit qu'elle reste un détail local.
    float marginal = smoothstep(0.05, 0.35, concentration)
        * (1.0 - smoothstep(0.55, 0.85, concentration))
        * (1.0 - shelf);
    float floes = fbm(q / 22.0, 3, 0.55, 2.0, s + 150007u);
    float floe_mask = smoothstep(-0.12, 0.18, floes + (concentration - 0.45) * 0.8);
    concentration *= mix(1.0, floe_mask, marginal);

    if (concentration < 0.03) {
        imageStore(ice_caps_texture, pixel, NO_ICE);
        return;
    }

    vec3 young_ice;
    vec3 old_ice;
    vec3 shelf_ice;
    seaIcePalette(young_ice, old_ice, shelf_ice);
    float surface = fbm(q / 5.0, 2, 0.5, 2.0, s + 170003u);
    float age = clamp(thermal * 0.85 + surface * 0.08, 0.0, 1.0);
    vec3 color = mix(young_ice, old_ice, age);
    color = mix(color, shelf_ice, shelf);
    color *= 0.97 + surface * 0.03;
    imageStore(ice_caps_texture, pixel, vec4(clamp(color, 0.0, 1.0), clamp(concentration, 0.0, 1.0)));
}
