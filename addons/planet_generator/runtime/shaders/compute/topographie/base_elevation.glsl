#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// BASE ELEVATION SHADER - Étape 0 : Génération Topographique de Base
// ============================================================================
// Génère une heightmap initiale avec :
// - Croûte continentale ou océanique portée par les plaques (affinité lissée
//   entre plaques + bruit continental), seuil exact au percentile océan
// - Plateau continental, talus et plaine abyssale aux rangs océaniques fixés
// - Orogenèse aux frontières convergentes (collision, cordillère et fosse de
//   subduction, arc insulaire), rifts aux frontières divergentes continentales
// - Altitudes et profondeurs maximales bornées selon la gravité
// - Seamless sur l'axe X (projection cylindrique équivalente de Lambert)
//
// Entrées (UBO) :
// - seed           : Graine de génération
// - width, height  : Dimensions de la texture
// - elevation_modifier : Amplificateur d'altitude
// - sea_level      : Niveau de la mer
// - cylinder_radius: Rayon du cylindre pour le bruit (width / (2*PI))
// - ocean_threshold: seuil du champ de croûte au percentile océan demandé
// - pass_mode      : 0 = génération, 1 = histogramme du champ grossier,
//                    2 = histogramme du champ de croûte complet
//
// Sorties :
// - GeoTexture (RGBA32F) : R=height, G=bedrock, B=sediment, A=water_height
// - PlatesTexture (RGBA32F) : R=plate_id, G=border_dist, B=plate_elevation, A=is_oceanic
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// === BINDINGS ===

// Texture de sortie : GeoTexture (état géophysique dense)
// R = height (mètres)
// G = bedrock (résistance 0-1)
// B = sediment (épaisseur sédiments, 0 au départ)
// A = water height (colonne d'eau)
layout(set = 0, binding = 0, rgba32f) uniform writeonly image2D geo_texture;

// Texture de sortie : PlatesTexture (plaques tectoniques)
// R = plate_id (numéro de plaque 0-11)
// G = velocity_x (composante X de la vélocité de la plaque)
// B = velocity_y (composante Y de la vélocité de la plaque)  
// A = convergence_type (-1=divergence, 0=transformante, +1=convergence)
layout(set = 0, binding = 1, rgba32f) uniform writeonly image2D plates_texture;

// Uniform Buffer : Paramètres globaux de génération
layout(set = 1, binding = 0, std140) uniform GenerationParams {
    uint seed;              // Graine de génération
    uint width;             // Largeur texture
    uint height;            // Hauteur texture
    float elevation_modifier; // Altitude additionnelle (terrain_scale, m)
    float sea_level;        // Niveau de la mer
    float cylinder_radius;  // Rayon cylindre = width / (2*PI)
    float ocean_threshold;  // Seuil croûte océanique/continentale, percentile exact
    float pass_mode;        // 0 = génération, 1 = champ grossier, 2 = champ complet
    float planet_radius_km; // Échelle physique, indépendante de la texture
    uint active_plate_count;// Nombre de plaques adapté à la surface
    float feature_frequency_scale;
    float chain_width_km;   // Largeur physique de référence des chaînes
    float shelf_threshold;  // Champ au bas du plateau continental (percentile)
    float slope_threshold;  // Champ au pied du talus continental (percentile)
    float max_elevation_m;  // Relief maximal soutenable (dépend de la gravité)
    float max_depth_m;      // Profondeur maximale des fosses (idem)
    float tectonic_rate;    // Vitesse relative des plaques (taux d'expansion / 50 km/Ma)
    float coarse_threshold; // seuil du champ sans détail de côte (passe 1)
    float _pad0;
    float _pad1;
} params;

// Histogramme du bruit continental (pass_mode = 1). La phase en déduit le
// seuil exact au percentile océan demandé, sans table empirique.
const uint NOISE_HISTOGRAM_BINS = 4096u;
const float NOISE_HISTOGRAM_MIN = -1.5;
const float NOISE_HISTOGRAM_MAX = 1.5;
layout(set = 2, binding = 0, std430) buffer NoiseHistogram {
    uint bins[];
} noise_histogram;

// ============================================================================
// CONSTANTES
// ============================================================================

const float PI = 3.14159265359;
const float TAU = 6.28318530718;
const int MAX_PLATES = 48;

// ============================================================================
// FONCTIONS UTILITAIRES - Bruit (Simplex/Value Noise)
// ============================================================================

// Hash function pour générer du pseudo-aléatoire reproductible
uint hash(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

uint hash2(uvec2 v) {
    return hash(v.x ^ hash(v.y));
}

uint hash3(uvec3 v) {
    return hash(v.x ^ hash(v.y ^ hash(v.z)));
}

// Valeur aléatoire normalisée [0, 1] à partir d'un hash
float rand(uint h) {
    return float(h) / 4294967295.0;
}

// Deux valeurs aléatoires [0, 1] pour les centres de plaques
vec2 rand2(uint h) {
    return vec2(rand(h), rand(hash(h + 1u)));
}

// Gradient 3D pour Simplex noise
vec3 grad3(uint h) {
    uint idx = h & 15u;
    float u = idx < 8u ? 1.0 : -1.0;
    float v = (idx & 4u) != 0u ? 1.0 : -1.0;
    float w = (idx & 2u) != 0u ? 1.0 : -1.0;
    return vec3(u, v, w);
}

// Fonction de lissage (smoothstep quintic pour de meilleurs dérivées)
float fade(float t) {
    return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

// Value Noise 3D - Version corrigée pour coordonnées négatives
float valueNoise3D(vec3 p, uint seed_offset) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    
    // Utiliser fade pour le lissage
    vec3 u = vec3(fade(f.x), fade(f.y), fade(f.z));
    
    // CORRECTION: Utiliser mod pour éviter les coordonnées négatives
    // On ajoute un grand offset pour garantir des valeurs positives
    const float BIG_OFFSET = 10000.0;
    ivec3 ii = ivec3(i + BIG_OFFSET);
    uint ix = uint(ii.x) + seed_offset;
    uint iy = uint(ii.y);
    uint iz = uint(ii.z);
    
    // Échantillonner 8 coins du cube avec hash robuste
    float c000 = rand(hash(ix ^ hash(iy ^ hash(iz))));
    float c100 = rand(hash((ix+1u) ^ hash(iy ^ hash(iz))));
    float c010 = rand(hash(ix ^ hash((iy+1u) ^ hash(iz))));
    float c110 = rand(hash((ix+1u) ^ hash((iy+1u) ^ hash(iz))));
    float c001 = rand(hash(ix ^ hash(iy ^ hash(iz+1u))));
    float c101 = rand(hash((ix+1u) ^ hash(iy ^ hash(iz+1u))));
    float c011 = rand(hash(ix ^ hash((iy+1u) ^ hash(iz+1u))));
    float c111 = rand(hash((ix+1u) ^ hash((iy+1u) ^ hash(iz+1u))));
    
    // Interpolation trilinéaire
    float x00 = mix(c000, c100, u.x);
    float x10 = mix(c010, c110, u.x);
    float x01 = mix(c001, c101, u.x);
    float x11 = mix(c011, c111, u.x);
    
    float xy0 = mix(x00, x10, u.y);
    float xy1 = mix(x01, x11, u.y);
    
    return mix(xy0, xy1, u.z) * 2.0 - 1.0; // Remap [-1, 1]
}

// Simplex Noise 3D (version simplifiée pour GPU)
// Basé sur l'implémentation de Stefan Gustavson
const float F3 = 0.333333333;
const float G3 = 0.166666667;

float simplexNoise3D(vec3 p, uint seed_offset) {
    // Skew
    float s = (p.x + p.y + p.z) * F3;
    vec3 i = floor(p + s);
    float t = (i.x + i.y + i.z) * G3;
    vec3 x0 = p - (i - t);
    
    // Déterminer quel simplexe
    vec3 g = step(x0.yzx, x0.xyz);
    vec3 l = 1.0 - g;
    vec3 i1 = min(g.xyz, l.zxy);
    vec3 i2 = max(g.xyz, l.zxy);
    
    vec3 x1 = x0 - i1 + G3;
    vec3 x2 = x0 - i2 + 2.0 * G3;
    vec3 x3 = x0 - 1.0 + 3.0 * G3;
    
    // CORRECTION: Offset pour éviter les négatifs
    const float BIG_OFFSET = 10000.0;
    ivec3 ii = ivec3(i + BIG_OFFSET);
    uint ix = uint(ii.x) + seed_offset;
    uint iy = uint(ii.y);
    uint iz = uint(ii.z);
    
    vec4 w;
    w.x = 0.6 - dot(x0, x0);
    w.y = 0.6 - dot(x1, x1);
    w.z = 0.6 - dot(x2, x2);
    w.w = 0.6 - dot(x3, x3);
    
    w = max(w, 0.0);
    vec4 w4 = w * w * w * w;
    
    // Gradients avec hash corrigé
    vec3 g0 = grad3(hash(ix ^ hash(iy ^ hash(iz))));
    ivec3 ii1 = ivec3(i + i1 + BIG_OFFSET);
    vec3 g1 = grad3(hash(uint(ii1.x) + seed_offset ^ hash(uint(ii1.y) ^ hash(uint(ii1.z)))));
    ivec3 ii2 = ivec3(i + i2 + BIG_OFFSET);
    vec3 g2 = grad3(hash(uint(ii2.x) + seed_offset ^ hash(uint(ii2.y) ^ hash(uint(ii2.z)))));
    ivec3 ii3 = ivec3(i + vec3(1.0) + BIG_OFFSET);
    vec3 g3 = grad3(hash(uint(ii3.x) + seed_offset ^ hash(uint(ii3.y) ^ hash(uint(ii3.z)))));
    
    vec4 n = vec4(dot(g0, x0), dot(g1, x1), dot(g2, x2), dot(g3, x3));
    
    return 32.0 * dot(w4, n);
}

// ============================================================================
// FONCTIONS fBm (Fractional Brownian Motion)
// ============================================================================

// fBm classique avec paramètres configurables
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

// fBm avec Simplex noise
float fbmSimplex(vec3 p, int octaves, float gain, float lacunarity, uint seed_offset) {
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;
    float maxValue = 0.0;
    
    for (int i = 0; i < octaves; i++) {
        value += amplitude * simplexNoise3D(p * frequency, seed_offset + uint(i) * 1000u);
        maxValue += amplitude;
        amplitude *= gain;
        frequency *= lacunarity;
    }
    
    return value / maxValue;
}

// Ridged Multifractal (pour les crêtes de montagnes)
float ridgedMultifractal(vec3 p, int octaves, float gain, float lacunarity, uint seed_offset) {
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;
    float weight = 1.0;
    
    for (int i = 0; i < octaves; i++) {
        float signal = simplexNoise3D(p * frequency, seed_offset + uint(i) * 1000u);
        signal = 1.0 - abs(signal); // Créer des crêtes
        signal = signal * signal;   // Accentuer
        signal *= weight;
        weight = clamp(signal * 2.0, 0.0, 1.0);
        
        value += signal * amplitude;
        amplitude *= gain;
        frequency *= lacunarity;
    }
    
    return value;
}


// ============================================================================
// DÉTAIL À ÉCHELLE PHYSIQUE (côtes fractales, micro-relief)
// ============================================================================
// Les octaves sont définies en kilomètres, pas en cellules : la forme des
// continents ne dépend pas de la résolution. La série s'arrête à
// MIN_DETAIL_CELLS cellules, en dessous le bruit ne ferait que du moucheté
// (repliement sous la maille). Pas de normalisation par la somme des
// amplitudes : les octaves larges gardent la même amplitude quelle que soit
// la résolution, seules les plus fines apparaissent ou non.
const float MIN_DETAIL_CELLS = 2.5;
const int MAX_DETAIL_OCTAVES = 12;

// Côté d'une cellule en km (aire équivalente, 1 km² sur la grille logique).
float cellSizeKm() {
    return params.planet_radius_km * sqrt(4.0 * PI / float(max(params.width * params.height, 1u)));
}

// Nombre d'octaves (lacunarité 2) de lambda0Km jusqu'à MIN_DETAIL_CELLS cellules.
int detailOctaves(float lambda0Km, float minCells) {
    float finest = minCells * cellSizeKm();
    if (lambda0Km < finest) return 0;
    return clamp(int(floor(log2(lambda0Km / finest))) + 1, 0, MAX_DETAIL_OCTAVES);
}

// fBm simplex de longueur d'onde de départ lambda0Km ; amplitude 1 pour la
// première octave, `gain` pour la suivante, etc.
float physicalFbm(vec3 unitRot, float lambda0Km, float gain, float minCells, uint seedOff) {
    int n = detailOctaves(lambda0Km, minCells);
    float value = 0.0;
    float amp = 1.0;
    vec3 p = unitRot * (params.planet_radius_km / max(lambda0Km, 1e-3));
    for (int i = 0; i < MAX_DETAIL_OCTAVES; i++) {
        if (i >= n) break;
        value += amp * simplexNoise3D(p, seedOff + uint(i) * 1013u);
        amp *= gain;
        p *= 2.0;
    }
    return value;
}

// Crêtes ramifiées : multifractale « ridged » (Musgrave) à échelle physique.
// Chaque octave est pondérée par le signal de la précédente : les crêtes
// fines naissent sur les crêtes larges et s'en écartent en branches, les
// vallées restent lisses. Coordonnées déformées pour casser le parallélisme.
// Résultat dans [0, 1] ; RIDGE_MEAN sert de niveau de référence (vallées en
// dessous, arêtes au-dessus).
const float RIDGE_MEAN = 0.32;
float physicalRidges(vec3 unitRot, float lambda0Km, uint seedOff) {
    int n = detailOctaves(lambda0Km, MIN_DETAIL_CELLS);
    vec3 p = unitRot * (params.planet_radius_km / max(lambda0Km, 1e-3));
    vec3 warp = vec3(
        simplexNoise3D(p * 0.5, seedOff + 71u),
        simplexNoise3D(p * 0.5, seedOff + 72u),
        simplexNoise3D(p * 0.5, seedOff + 73u));
    p += warp * 0.6;
    float value = 0.0;
    float amp = 0.55;
    float weight = 1.0;
    float norm = 0.0;
    for (int i = 0; i < MAX_DETAIL_OCTAVES; i++) {
        if (i >= n) break;
        float signal = 1.0 - abs(simplexNoise3D(p, seedOff + uint(i) * 2027u));
        signal *= signal;
        signal *= weight;
        weight = clamp(signal * 1.6, 0.0, 1.0);
        value += signal * amp;
        norm += amp;
        amp *= 0.5;
        p *= 2.0;
    }
    // Normalisé sur les octaves présentes : le niveau moyen dérive peu avec
    // la résolution (l'hypsométrie reste comparable d'une grille à l'autre).
    return norm > 0.0 ? value / norm : RIDGE_MEAN;
}


// Détail de côte : fBm simplex de ~8 fois la plus fine octave du bruit
// continental jusqu'à quelques cellules. Gain 0,6 (exposant de Hurst ~0,74) :
// dimension fractale de la côte ~1,28 mesurée (Bretagne ou Grande-Bretagne :
// 1,2 à 1,3) ; arrêt à 3 cellules pour ne pas moucheter le rivage.
const float COAST_DETAIL_AMPLITUDE = 0.36;
const float COAST_DETAIL_GAIN = 0.6;
const float COAST_DETAIL_MIN_CELLS = 3.0;
float coastDetail(vec3 unitRot, float continentalFreqUnit) {
    float lambda0 = params.planet_radius_km / max(continentalFreqUnit * 4.0, 1e-3);
    // Côtes découpées (rias, fjords, archipels) ou régulières selon les
    // régions : modulation à l'échelle de ~20 fois lambda0.
    float region = simplexNoise3D(unitRot * (params.planet_radius_km / (20.0 * lambda0)), params.seed + 626262u);
    float rugged = mix(0.35, 1.6, smoothstep(-0.45, 0.45, region));
    return COAST_DETAIL_AMPLITUDE * rugged
        * physicalFbm(unitRot, lambda0, COAST_DETAIL_GAIN, COAST_DETAIL_MIN_CELLS, params.seed + 515151u);
}

// ============================================================================
// COORDONNÉES - voir shaders/common/planet_geometry.glslinc
// ============================================================================
// Le bruit est échantillonné sur la sphère de rayon cylinder_radius
// (pg_cell_sphere_point) et les plaques sur la sphère unité. Un UV uniforme
// (u = longitude, v = (1 - sin(latitude)) / 2) donne un point uniforme sur la
// sphère : les centres de plaques ne se concentrent plus aux pôles.

// Distance géodésique (arc de grand cercle) entre deux points sur la sphère
float geodesicDistance(vec3 p1, vec3 p2) {
    float cosAngle = clamp(dot(p1, p2), -1.0, 1.0);
    return acos(cosAngle);  // Retourne angle en radians [0, π]
}

// ============================================================================
// PLAQUES TECTONIQUES (Voronoi Sphérique avec Domain Warping)
// ============================================================================

// Génère les centres des plaques tectoniques en coordonnées UV [0,1]
vec2 getPlateCenter(int plateId, uint seed) {
    uint h = hash(uint(plateId) + seed * 7919u);
    vec2 center = rand2(h);
    return center;
}

// Génère la vélocité d'une plaque (direction + magnitude)
// Retourne vec2 en coordonnées tangentielles (vx, vy) normalisé
vec2 getPlateVelocity(int plateId, uint seed) {
    uint h1 = hash(uint(plateId) + seed * 4421u);
    uint h2 = hash(uint(plateId) + seed * 6619u);
    
    // Angle de mouvement [0, 2π]
    float angle = rand(h1) * TAU;
    // Vitesse normalisée [0.3, 1.0] - évite les plaques immobiles
    float speed = 0.3 + rand(h2) * 0.7;
    
    return vec2(cos(angle), sin(angle)) * speed;
}

// Distance cyclique sur X (wrap horizontal pour continuité)
float cyclicDistanceX(float x1, float x2, float width) {
    float dx = abs(x1 - x2);
    return min(dx, width - dx);
}

// Bruit 2D simple pour perturber les coordonnées Voronoi
// Version corrigée avec offset pour éviter les négatifs
vec2 noise2D(vec2 p, uint seed) {
    // Offset pour garantir des valeurs positives
    vec2 pp = p + vec2(1000.0);
    vec2 i = floor(pp);
    vec2 f = fract(pp);
    
    // Smoothstep pour interpolation
    vec2 u = f * f * (3.0 - 2.0 * f);
    
    // Convertir en uint de façon sûre
    uint ix = uint(i.x);
    uint iy = uint(i.y);
    
    // 4 coins avec hash robuste
    float a = rand(hash(ix + seed ^ hash(iy)));
    float b = rand(hash(ix + 1u + seed ^ hash(iy)));
    float c = rand(hash(ix + seed ^ hash(iy + 1u)));
    float d = rand(hash(ix + 1u + seed ^ hash(iy + 1u)));
    
    float nx = mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    
    // Deuxième composante avec offset
    uint seed2 = seed + 1000u;
    float a2 = rand(hash(ix + seed2 ^ hash(iy)));
    float b2 = rand(hash(ix + 1u + seed2 ^ hash(iy)));
    float c2 = rand(hash(ix + seed2 ^ hash(iy + 1u)));
    float d2 = rand(hash(ix + 1u + seed2 ^ hash(iy + 1u)));
    
    float ny = mix(mix(a2, b2, u.x), mix(c2, d2, u.x), u.y);
    
    return vec2(nx, ny) * 2.0 - 1.0;  // [-1, 1]
}

// Perturbation multi-octaves pour les bordures de plaques (Domain Warping).
// Le décalage est un vecteur 3D appliqué sur la sphère unité : aucune
// distorsion aux pôles, continuité naturelle en longitude.
vec3 domainWarp(vec3 p, uint seed) {
    vec3 offset = vec3(0.0);
    float amplitude = 0.035;
    float frequency = 3.0;  // Sur la sphère unité
    
    // 4 octaves pour variété organique
    for (int i = 0; i < 4; i++) {
        float ox = valueNoise3D(p * frequency, seed + uint(i) * 5000u);
        float oy = valueNoise3D(p * frequency, seed + uint(i) * 5000u + 500u);
        float oz = valueNoise3D(p * frequency, seed + uint(i) * 5000u + 250u);
        // 0.035 en UV valait environ 0.11 à 0.22 rad ; 4.7 x 0.035 ~ 0.165 rad.
        offset += vec3(ox, oy, oz) * amplitude * 4.7;
        amplitude *= 0.5;
        frequency *= 2.0;
    }
    
    return offset;
}

// ============================================================================
// PLAQUES TECTONIQUES (Voronoi sphérique, nature continentale par plaque)
// ============================================================================

// Affinité continentale d'une plaque, dans [-1, 1]. Le seuil au percentile
// (passe d'histogramme) décide ensuite quelles plaques portent les continents :
// plus l'océan demandé est vaste, moins il y a de plaques continentales.
float plateAffinity(int plateId, uint seed) {
    float r = rand(hash(uint(plateId) * 2654435761u + seed * 1013u + 5381u));
    // Légère asymétrie : quelques plaques franchement continentales, une
    // majorité de plaques à dominante océanique.
    return r * 2.0 - 1.0;
}

// Poids du bruit continental dans le champ de nature de la croûte. Le reste
// vient de l'affinité lissée des plaques.
const float PLATE_FIELD_WEIGHT = 0.55;
const float NOISE_FIELD_WEIGHT = 0.60;
// Demi-largeur (unités du champ) de la transition entre plaque océanique et
// continentale pour le choix du type de frontière : large, pour que le type
// ne bascule pas d'une cellule à l'autre au gré du bruit.
const float PLATE_NATURE_BAND = 0.25;
// Atténuation des creux du détail de côte loin à l'intérieur des terres
// (en unités du champ de croûte au-dessus du seuil grossier).
const float INLAND_DETAIL_FIELD = 0.06;
const float INLAND_DETAIL_DAMP = 0.7;
// Largeur (unités du champ) au-dessus de la côte grossière sur laquelle une
// crique océanique perd progressivement le soulèvement tectonique.
const float INLET_FIELD_BAND = 0.03;
// Pas d'échantillonnage de la passe 1 (la phase lit le total de l'histogramme).
const int COARSE_SAMPLE_STEP = 4;
// Marges actives : portée (en largeurs de chaîne) et force de l'atténuation
// du détail de côte près des frontières de plaques.
const float ACTIVE_MARGIN_CHAINS = 4.0;
const float ACTIVE_MARGIN_DAMP = 0.85;
// Micro-relief des terres : longueur d'onde de départ, amplitude de base et
// part de l'altitude ; amplitude des crêtes en part du soulèvement.
const float HILLS_LAMBDA_KM = 40.0;
const float HILLS_BASE_M = 45.0;
const float HILLS_RELATIVE = 0.20;
const float HILLS_BOUNDARY_DAMP = 0.9;
// Gain élevé : l'énergie va aux petites longueurs d'onde (collines,
// vallons), peu aux ondulations de 40 km qui passeraient pour des vallées.
const float HILLS_GAIN = 0.7;
const float RIDGE_RELATIVE = 0.72;
const float RIDGE_VALLEY_FACTOR = 0.5;
// Longueur d'onde de départ des crêtes, en largeurs de chaîne.
const float RIDGE_LAMBDA_CHAINS = 2.0;

struct PlateInfo {
    int plateId;
    int secondPlateId;
    float borderDist;        // (d2 - d1) en radians sur le point déformé
    float borderStrength;
    vec2 velocity1;
    vec2 velocity2;
    float convergence;       // > 0 : convergence, < 0 : divergence
    float smoothedAffinity;  // affinité continentale lissée entre plaques
    vec3 warpedPoint;        // point déformé (domain warping) sur la sphère unité
    float minDist;           // distance angulaire au centre de la plaque
};

// Trouve la plaque la plus proche avec Voronoi SPHÉRIQUE + domain warping, et
// lisse l'affinité continentale des plaques voisines (pondération
// exponentielle de la distance) pour que les marges ne soient pas des
// segments de Voronoï.
PlateInfo findClosestPlate(vec3 unitPoint, uint seed) {
    PlateInfo info;

    vec3 pointOnSphere = normalize(unitPoint + domainWarp(pg_noise_rotate(unitPoint), seed));

    float minDist = 1e10;
    float secondDist = 1e10;
    int closestPlate = 0;
    int secondPlate = 0;
    vec2 closestCenter = vec2(0.0);
    vec2 secondCenter = vec2(0.0);
    float dists[MAX_PLATES];

    for (int i = 0; i < MAX_PLATES; i++) {
        if (i >= int(params.active_plate_count)) break;
        vec2 centerUV = getPlateCenter(i, seed);
        vec3 centerOnSphere = pg_uv_to_unit_vector(centerUV);
        float dist = geodesicDistance(pointOnSphere, centerOnSphere);
        dists[i] = dist;

        if (dist < minDist) {
            secondDist = minDist;
            secondPlate = closestPlate;
            secondCenter = closestCenter;
            minDist = dist;
            closestPlate = i;
            closestCenter = centerUV;
        } else if (dist < secondDist) {
            secondDist = dist;
            secondPlate = i;
            secondCenter = centerUV;
        }
    }

    // Lissage de l'affinité : échelle angulaire proportionnelle à la taille
    // moyenne d'une plaque (indépendante de la résolution).
    float plateScale = sqrt(4.0 * PI / float(max(params.active_plate_count, 1u)));
    float tau = 0.22 * plateScale;
    float wsum = 0.0;
    float asum = 0.0;
    for (int i = 0; i < MAX_PLATES; i++) {
        if (i >= int(params.active_plate_count)) break;
        float wgt = exp(-(dists[i] - minDist) / tau);
        wsum += wgt;
        asum += wgt * plateAffinity(i, seed);
    }

    float borderDist = secondDist - minDist;
    float chainWidthAngle = params.chain_width_km / max(params.planet_radius_km, 1.0);
    float borderStrength = clamp(exp(-borderDist / max(chainWidthAngle, 0.0001)), 0.0, 1.0);

    vec2 vel1 = getPlateVelocity(closestPlate, seed);
    vec2 vel2 = getPlateVelocity(secondPlate, seed);

    // Direction centre1 -> centre2 projetée dans le plan tangent local, en
    // composantes (est, nord) comme les vélocités des plaques.
    vec3 c1 = pg_uv_to_unit_vector(closestCenter);
    vec3 c2 = pg_uv_to_unit_vector(secondCenter);
    vec3 toSecond3 = c2 - c1;
    vec2 toSecond = vec2(
        dot(toSecond3, pg_east_at(pointOnSphere)),
        dot(toSecond3, pg_north_at(pointOnSphere))
    );
    vec2 borderNormal = length(toSecond) > 1e-8 ? normalize(toSecond) : vec2(1.0, 0.0);
    vec2 relVel = vel1 - vel2;
    float convergence = -dot(relVel, borderNormal);  // Positif = rapprochement

    info.plateId = closestPlate;
    info.secondPlateId = secondPlate;
    info.borderDist = borderDist;
    info.borderStrength = borderStrength;
    info.velocity1 = vel1;
    info.velocity2 = vel2;
    info.convergence = convergence;
    info.smoothedAffinity = asum / max(wsum, 1e-6);
    info.warpedPoint = pointOnSphere;
    info.minDist = minDist;
    return info;
}

// Champ de nature de la croûte : > ocean_threshold = croûte continentale.
float crustField(float affinity, float continentalNoise) {
    return PLATE_FIELD_WEIGHT * affinity + NOISE_FIELD_WEIGHT * continentalNoise;
}

float gaussian(float x, float sigma) {
    float t = x / max(sigma, 1e-3);
    return exp(-0.5 * t * t);
}

// Relief tectonique aux frontières de plaques, en mètres, selon le type de
// frontière et la vitesse relative :
// - convergence continent-continent : chaîne de collision et plateau d'arrière-pays ;
// - convergence océan-continent : fosse côté océan, cordillère côté continent ;
// - convergence océan-océan : fosse sur la plaque plongeante, arc insulaire sur l'autre ;
// - divergence continentale : rift (fossé et épaulements) ;
// - divergence océanique : la dorsale vient de l'âge de croûte (phase crust_age).
// La cellule appartient toujours à info.plateId (part continentale k1).
// Vitesse de convergence (> 0) ou de divergence (< 0) entre la plaque p1 et
// la plaque p2, projetée sur la direction p1 -> p2 dans le plan tangent.
float pairConvergence(int p1, int p2, vec3 pointOnSphere, uint seed) {
    vec3 c1 = pg_uv_to_unit_vector(getPlateCenter(p1, seed));
    vec3 c2 = pg_uv_to_unit_vector(getPlateCenter(p2, seed));
    vec3 toSecond3 = c2 - c1;
    vec2 toSecond = vec2(
        dot(toSecond3, pg_east_at(pointOnSphere)),
        dot(toSecond3, pg_north_at(pointOnSphere))
    );
    vec2 normal = length(toSecond) > 1e-8 ? normalize(toSecond) : vec2(1.0, 0.0);
    return -dot(getPlateVelocity(p1, seed) - getPlateVelocity(p2, seed), normal);
}

// Relief dû à la frontière entre la plaque de la cellule (p1) et la plaque
// voisine p2, à dKm de cette frontière. Calculé pour chaque voisine, et non
// pour la seule deuxième plaque la plus proche : changer de « deuxième
// plaque » ne crée donc pas de marche dans le relief.
float boundaryRelief(int p1, int p2, float dKm, float conv, float k1, float k2,
        float ridge, float segment, float tex, uint seed) {
    float W = max(params.chain_width_km, 1.0);
    conv = clamp(conv, -1.6, 1.6) * params.tectonic_rate;
    // Plaque plongeante d'une subduction océan-océan : la plus « ancienne »,
    // ici celle de plus petit hachage.
    bool firstSubducts = hash(uint(p1) + seed) < hash(uint(p2) + seed);

    // Les types de frontière se mélangent selon la part continentale de
    // chaque plaque (k1, k2) : pas de saut de profil quand le bruit fait
    // basculer localement la nature d'une plaque.
    float both = k1 * k2;
    float oc12 = k1 * (1.0 - k2);   // plaque 1 continentale, 2 océanique
    float oc21 = (1.0 - k1) * k2;   // l'inverse
    float oo = (1.0 - k1) * (1.0 - k2);

    float relief = 0.0;
    // Coupures douces autour de |conv| = 0,15 (frontière transformante).
    float convW = smoothstep(0.10, 0.25, conv);
    float divW = smoothstep(0.10, 0.25, -conv);
    float transW = 1.0 - convW - divW;
    if (convW > 0.0) {
        // Même une convergence lente bâtit une chaîne continue ; la vitesse
        // relative règle sa hauteur.
        float c = mix(0.45, 1.0, smoothstep(0.15, 1.1, conv)) * min(params.tectonic_rate, 1.6);
        // Collision : chaîne axiale et vaste plateau d'arrière-pays.
        float collision = (2000.0 + 2400.0 * tex) * gaussian(dKm, 3.0 * W)
            + 700.0 * mix(0.7, 1.0, ridge) * gaussian(dKm, 4.5 * W);
        // Subduction : coordonnée signée commune aux deux plaques, nulle à la
        // frontière et positive vers la plaque chevauchante (le continent ;
        // en océan-océan, la plaque de plus grand hachage).
        float sCont = dKm;                       // cellule sur la plaque continentale
        float sOcean = -dKm;                     // cellule sur la plaque plongeante
        float cordillera = (1800.0 + 2300.0 * tex) * gaussian(dKm - 3.0 * W, 2.0 * W)
            + 400.0 * gaussian(dKm - 3.0 * W, 3.5 * W);
        float ocTrenchOver = -2600.0 * gaussian(sCont, 1.8 * W);
        float ocTrenchUnder = -2600.0 * gaussian(sOcean, 1.8 * W);
        float sOO = firstSubducts ? -dKm : dKm;
        float ooProfile = -2900.0 * gaussian(sOO, 1.8 * W)
            + 3100.0 * mix(0.35, 1.0, ridge) * segment * gaussian(sOO - 3.0 * W, 1.2 * W);
        relief = c * (both * collision
            + oc12 * (ocTrenchOver + cordillera)
            + oc21 * ocTrenchUnder
            + oo * ooProfile) * convW;
    }
    if (divW > 0.0) {
        float dv = smoothstep(0.15, 1.1, -conv);
        // Rift continental : fossé axial et épaulements soulevés. La dorsale
        // océanique vient de l'âge de croûte (phase crust_age).
        float rift = -650.0 * gaussian(dKm, 1.1 * W)
            + 800.0 * mix(0.6, 1.0, ridge) * gaussian(dKm - 2.6 * W, 1.3 * W);
        relief += dv * both * rift * divW;
    }
    // Frontière transformante : légère déformation.
    relief += transW * 150.0 * (ridge - 0.4) * gaussian(dKm, 1.5 * W);
    return relief;
}

// Relief tectonique vu depuis la plaque `self` (distance angulaire selfDist
// à son centre) : maximum des soulèvements et minimum des creusements sur
// toutes les frontières de cette plaque.
float plateViewRelief(int self, float selfDist, vec3 warpedPoint, float kSelf,
        float continentalNoise, float warp, float ridge, float segment, float tex, uint seed) {
    float R = max(params.planet_radius_km, 1.0);
    float W = max(params.chain_width_km, 1.0);
    float uplift = 0.0;
    float incision = 0.0;
    for (int j = 0; j < MAX_PLATES; j++) {
        if (j >= int(params.active_plate_count)) break;
        if (j == self) continue;
        vec3 cj = pg_uv_to_unit_vector(getPlateCenter(j, seed));
        float bd = geodesicDistance(warpedPoint, cj) - selfDist;
        float dKm = abs(0.5 * bd * R + warp * W * 0.9);
        if (dKm > W * 20.0) continue;
        float conv = pairConvergence(self, j, warpedPoint, seed);
        float kj = smoothstep(params.ocean_threshold - PLATE_NATURE_BAND, params.ocean_threshold + PLATE_NATURE_BAND,
            crustField(plateAffinity(j, seed), continentalNoise));
        float r = boundaryRelief(self, j, dKm, conv, kSelf, kj, ridge, segment, tex, seed);
        uplift = max(uplift, r);
        incision = min(incision, r);
    }
    return uplift + incision;
}

// Relief tectonique total. Près d'une frontière, les vues des deux plaques
// sont mélangées (moitié-moitié sur la frontière) : les reliefs issus d'une
// troisième plaque ne s'arrêtent pas net sur la frontière.
float tectonicRelief(PlateInfo info, float k1, float continentalNoise, vec3 coords, uint seed) {
    float R = max(params.planet_radius_km, 1.0);
    float W = max(params.chain_width_km, 1.0);
    vec3 physicalCoords = coords / max(params.cylinder_radius, 1.0);
    float warp = fbm(physicalCoords * 6.5, 4, 0.58, 2.0, seed + 42731u);
    float ridge = clamp(ridgedMultifractal(
        physicalCoords * (8.0 * params.feature_frequency_scale), 4, 0.5, 2.0, seed + 64123u
    ), 0.0, 1.0);
    // Segmentation douce le long de la chaîne : les chaînes restent continues.
    float segment = mix(0.72, 1.0, smoothstep(-0.45, 0.35,
        fbm(physicalCoords * 3.0, 3, 0.55, 2.0, seed + 918273u)));
    float tex = mix(0.55, 1.2, ridge) * segment;

    // Partition de l'unité sur les plaques proches : chaque plaque pèse selon
    // sa distance à la cellule (poids 1 pour la plaque de la cellule, moitié-
    // moitié sur une frontière). Le relief reste continu aux frontières et
    // aux jonctions triples.
    float total = 0.0;
    float wsum = 0.0;
    for (int p = 0; p < MAX_PLATES; p++) {
        if (p >= int(params.active_plate_count)) break;
        float distP = geodesicDistance(info.warpedPoint, pg_uv_to_unit_vector(getPlateCenter(p, seed)));
        float dKm = 0.5 * (distP - info.minDist) * R;
        float t = dKm / (0.8 * W);
        float wp = max(exp(-t * t) - 0.01, 0.0);
        if (wp <= 0.0) continue;
        float kp = smoothstep(params.ocean_threshold - PLATE_NATURE_BAND, params.ocean_threshold + PLATE_NATURE_BAND,
            crustField(plateAffinity(p, seed), continentalNoise));
        total += wp * plateViewRelief(p, distP, info.warpedPoint, kp,
            continentalNoise, warp, ridge, segment, tex, seed);
        wsum += wp;
    }
    return total / max(wsum, 1e-6);
}

// Limite douce : linéaire jusqu'à `knee`, puis tend vers `limit`.
float softLimit(float x, float knee, float limit) {
    if (x <= knee) return x;
    float span = max(limit - knee, 1.0);
    return knee + span * tanh((x - knee) / span);
}

float softplus(float x, float k) {
    float t = x / k;
    if (t > 30.0) return x;
    return k * log(1.0 + exp(max(t, -40.0)));
}

// ============================================================================
// MAIN SHADER
// ============================================================================

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    // Passe 1 : un échantillon d'une cellule sur COARSE_SAMPLE_STEP² suffit
    // (cellules d'aire égale ; seul le facteur d'atténuation en dépend).
    if (params.pass_mode > 0.5 && params.pass_mode < 1.5
            && (pixel.x % COARSE_SAMPLE_STEP != 0 || pixel.y % COARSE_SAMPLE_STEP != 0)) {
        return;
    }

    vec3 unitPoint = pg_cell_unit_vector(pixel, params.width, params.height);
    vec3 coords = pg_noise_rotate(unitPoint) * params.cylinder_radius;

    float base_freq = 2.0 * params.feature_frequency_scale / params.cylinder_radius;
    float detail_freq = 1.504 * pow(params.feature_frequency_scale, 1.15) / params.cylinder_radius;
    float tectonic_freq = 0.4 * params.feature_frequency_scale / params.cylinder_radius;
    float continental_freq = 0.8 * params.feature_frequency_scale / params.cylinder_radius;

    // === NATURE DE LA CROÛTE (plaques + bruit continental) ===
    PlateInfo plateInfo = findClosestPlate(unitPoint, params.seed);
    vec3 rotUnit = pg_noise_rotate(unitPoint);
    float continentalNoise = fbm(coords * continental_freq, 6, 0.6, 2.0, params.seed + 77777u);
    // Côte fractale : le spectre du bruit continental est prolongé jusqu'à
    // quelques cellules, sinon la côte suit un contour lisse sous ~10 km. Le
    // détail entre dans le champ de croûte (seuil au percentile : ratio
    // océan exact, îles et baies), mais pas dans la nature des plaques ni le
    // type des frontières, qui restent à grande échelle : sinon le profil
    // tectonique basculerait d'une cellule à l'autre (murs).
    float coarseField = crustField(plateInfo.smoothedAffinity, continentalNoise);
    if (params.pass_mode > 0.5 && params.pass_mode < 1.5) {
        // Passe 1 : histogramme du champ grossier, pour situer la côte avant
        // d'y ajouter le détail.
        float t1 = (coarseField - NOISE_HISTOGRAM_MIN) / (NOISE_HISTOGRAM_MAX - NOISE_HISTOGRAM_MIN);
        uint bin1 = uint(clamp(t1 * float(NOISE_HISTOGRAM_BINS), 0.0, float(NOISE_HISTOGRAM_BINS - 1u)));
        atomicAdd(noise_histogram.bins[bin1], 1u);
        return;
    }
    float detail = coastDetail(rotUnit, continental_freq * params.cylinder_radius);
    // À l'intérieur des terres, les creux du détail sont atténués : la côte
    // se découpe en baies et en îles, sans semer de cuvettes marines au
    // milieu des plaines basses. Continu : le facteur ne s'applique qu'aux
    // valeurs négatives et vaut 1 sur la côte grossière.
    float inlandDamp = smoothstep(params.coarse_threshold, params.coarse_threshold + INLAND_DETAIL_FIELD, coarseField);
    if (detail < 0.0) detail *= 1.0 - INLAND_DETAIL_DAMP * inlandDamp;
    // Marges actives (frontières de plaques) : côtes plus régulières, comme
    // au Chili ou au Pérou ; le découpage fin y créerait des falaises
    // sous-marines artificielles entre fosse et cordillère.
    float chainAngle = max(params.chain_width_km, 1.0) / max(params.planet_radius_km, 1.0);
    float activeMargin = exp(-plateInfo.borderDist / (ACTIVE_MARGIN_CHAINS * chainAngle));
    detail *= 1.0 - ACTIVE_MARGIN_DAMP * activeMargin;
    float field = crustField(plateInfo.smoothedAffinity, continentalNoise + detail);

    if (params.pass_mode > 1.5) {
        float t = (field - NOISE_HISTOGRAM_MIN) / (NOISE_HISTOGRAM_MAX - NOISE_HISTOGRAM_MIN);
        uint bin = uint(clamp(t * float(NOISE_HISTOGRAM_BINS), 0.0, float(NOISE_HISTOGRAM_BINS - 1u)));
        atomicAdd(noise_histogram.bins[bin], 1u);
        return;
    }

    bool continental = field >= params.ocean_threshold;
    // Nature de chaque plaque à la frontière, avec le bruit local : une plaque
    // peut porter à la fois un continent et un domaine océanique.
    // Même formule des deux côtés de la frontière, pour que les deux plaques
    // s'accordent sur le type de frontière (profils continus).
    float k1 = smoothstep(params.ocean_threshold - PLATE_NATURE_BAND, params.ocean_threshold + PLATE_NATURE_BAND,
        crustField(plateAffinity(plateInfo.plateId, params.seed), continentalNoise));

    float noise1 = fbm(coords * base_freq, 8, 0.75, 2.0, params.seed);
    float noise2 = fbm(coords * base_freq, 8, 0.75, 2.0, params.seed + 10000u);
    float basinNoise = fbm(coords * continental_freq * 0.5, 4, 0.5, 2.0, params.seed + 88888u);

    float tectonic = tectonicRelief(plateInfo, k1, continentalNoise, coords, params.seed);
    tectonic *= 1.0 + clamp(params.elevation_modifier, 0.0, 10000.0) / 4000.0;

    float elevation;
    if (continental) {
        // === CROÛTE CONTINENTALE : toujours émergée avant ajustement ===
        // Rampe côtière en unités du champ : plaines littorales, puis
        // intérieur avec bassins sédimentaires et hauts plateaux.
        float df = field - params.ocean_threshold;
        float coastRamp = smoothstep(0.0, 0.10, df);
        float inland = smoothstep(0.03, 0.35, df);
        float basin01 = basinNoise * 0.5 + 0.5;
        float interior = mix(60.0, 330.0, inland)
            + 650.0 * inland * smoothstep(0.35, 0.85, basin01)
            - 140.0 * inland * (1.0 - smoothstep(0.10, 0.40, basin01));
        float roughness = noise1 * 520.0 * coastRamp;
        float extra = clamp(noise2, 0.0, 1.0) * params.elevation_modifier * 0.45 * coastRamp;
        float interiorNoise = fbmSimplex(coords * tectonic_freq, 6, 0.55, 2.0, params.seed + 20000u);
        float interiorRelief = interiorNoise * 160.0 * (1.0 - plateInfo.borderStrength) * coastRamp;
        float plains = interior * coastRamp + roughness + extra + interiorRelief;
        float raw = plains + max(tectonic, -600.0);
        // Micro-relief (collines, vallons) à échelle physique, plus marqué
        // sur les terres hautes : quelques dizaines de mètres en plaine,
        // quelques centaines sur les plateaux.
        float uplift = max(tectonic, 0.0);
        float hills = physicalFbm(rotUnit, HILLS_LAMBDA_KM, HILLS_GAIN, MIN_DETAIL_CELLS, params.seed + 616161u);
        // Près des frontières de plaques, ce sont les crêtes qui portent le
        // relief local : des collines génériques y dessineraient des vallons
        // parallèles à la frontière (faux canyons sur les grilles grossières).
        float hillsAmp = HILLS_BASE_M + HILLS_RELATIVE * max(plains, 0.0);
        hillsAmp *= coastRamp * (1.0 - HILLS_BOUNDARY_DAMP * activeMargin);
        // Chaînes : crêtes ramifiées dont l'amplitude suit le soulèvement
        // tectonique. Les vallées sont moins creusées que les arêtes ne sont
        // hautes : la ligne de crête reste continue, l'érosion (L11) creuse
        // ensuite les vallées.
        float ridgeAmp = RIDGE_RELATIVE * uplift * coastRamp;
        float ridges = 0.0;
        if (ridgeAmp > 1.0) {
            ridges = physicalRidges(rotUnit, RIDGE_LAMBDA_CHAINS * max(params.chain_width_km, 4.0), params.seed + 717171u) - RIDGE_MEAN;
            if (ridges < 0.0) ridges *= RIDGE_VALLEY_FACTOR;
        }
        raw += hills * hillsAmp + ridges * ridgeAmp;
        // Altitude strictement positive : la côte est fixée par le champ.
        // Les terres les plus basses sont littorales : si le remappage du
        // ratio océan doit immerger quelques cellules, ce sont des rivages et
        // non des cuvettes intérieures.
        elevation = 2.0 + 40.0 * coastRamp + softplus(raw, 25.0 + 60.0 * coastRamp);
    } else {
        // === CROÛTE OCÉANIQUE ET MARGE IMMERGÉE ===
        // Plateau continental (rang océanique le plus haut), talus, puis
        // plaine abyssale de référence (profondeur de dorsale) que la phase
        // crust_age approfondit selon l'âge de la croûte.
        float ridgeDepth = -2600.0;
        float shelfNoise = fbm(coords * base_freq * 2.0, 4, 0.5, 2.0, params.seed + 31337u);
        if (field >= params.shelf_threshold) {
            float t = (params.ocean_threshold - field) / max(params.ocean_threshold - params.shelf_threshold, 1e-5);
            float shelf = 8.0 + 150.0 * pow(clamp(t, 0.0, 1.0), 1.4) - shelfNoise * 25.0;
            // Limites douces (pas de valeur répétée) : entre -3 et -200 m.
            elevation = -(3.0 + softplus(shelf - 3.0, 6.0));
            elevation = -softLimit(-elevation, 170.0, 200.0);
        } else if (field >= params.slope_threshold) {
            float t = (params.shelf_threshold - field) / max(params.shelf_threshold - params.slope_threshold, 1e-5);
            elevation = mix(-170.0, ridgeDepth, pow(clamp(t, 0.0, 1.0), 0.8));
        } else {
            elevation = ridgeDepth + noise1 * 180.0;
        }
        // Les fosses creusent ; les arcs insulaires peuvent émerger. Une baie
        // ou une crique creusée par le détail de côte dans une terre grossière
        // ne reçoit pas le soulèvement de la cordillère voisine : elle reste
        // un bras de mer (fjord, ria) au lieu de ressortir en terre, ce qui
        // obligerait le remappage du ratio à noyer les plaines côtières.
        float coarseLand = smoothstep(params.coarse_threshold, params.coarse_threshold + INLET_FIELD_BAND, coarseField);
        elevation += min(tectonic, 0.0) + max(tectonic, 0.0) * (1.0 - coarseLand);
    }

    // Détail des hauts reliefs (crêtes), proportionnel à l'altitude.
    if (elevation > 2000.0) {
        float detail = clamp(fbm(coords * detail_freq, 4, 0.5, 2.0, params.seed + 40000u), 0.0, 1.0);
        elevation += detail * 400.0 * smoothstep(2000.0, 5000.0, elevation);
    }

    // === BORNES LIÉES À LA GRAVITÉ ===
    // Le plus haut relief soutenable varie comme 1/g (Everest sur Terre,
    // Olympus Mons sur Mars) ; même règle pour les fosses.
    elevation = softLimit(elevation, 0.6 * params.max_elevation_m, params.max_elevation_m);
    elevation = -softLimit(-elevation, 0.6 * params.max_depth_m, params.max_depth_m);

    float height = elevation;
    // Échelle physique (sphère unité) : indépendante de la résolution de la grille.
    float bedrock_noise = fbm(pg_noise_rotate(unitPoint) * 1.2, 4, 0.5, 2.0, params.seed + 50000u) * 0.3;
    float bedrock = clamp(0.5 + height / 10000.0 + bedrock_noise + plateInfo.borderStrength * 0.2, 0.0, 1.0);
    float sediment = 0.0;
    float water_height = max(0.0, params.sea_level - height);
    imageStore(geo_texture, pixel, vec4(height, bedrock, sediment, water_height));

    // PlatesTexture : plate_id, velocity_x, velocity_y, signal de frontière
    // signé (-1 divergent, +1 convergent, 0 à l'intérieur des plaques).
    float convergenceType = 0.0;
    if (plateInfo.convergence > 0.2) convergenceType = 1.0;
    else if (plateInfo.convergence < -0.2) convergenceType = -1.0;
    imageStore(plates_texture, pixel, vec4(
        float(plateInfo.plateId),
        plateInfo.velocity1.x,
        plateInfo.velocity1.y,
        convergenceType * plateInfo.borderStrength
    ));
}
