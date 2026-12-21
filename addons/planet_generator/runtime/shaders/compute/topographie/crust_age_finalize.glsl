#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// CRUST AGE FINALIZATION
// ============================================================================
//
// Ce shader est exécuté APRÈS le JFA pour convertir les distances en âge réel
// et calculer la subsidence thermique.
//
// FORMAT D'ENTRÉE (après JFA):
// - R = seed_x
// - G = seed_y  
// - B = distance² (en pixels²)
// - A = valid flag
//
// FORMAT DE SORTIE:
// - R = distance (km)
// - G = age (Ma)
// - B = subsidence (m)
// - A = valid flag
//
// La subsidence suit le modèle de refroidissement de la lithosphère:
// subsidence = 2800 * sqrt(age / 100)  [en mètres, pour age en Ma]
//
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

// ============================================================================
// BINDINGS
// ============================================================================

// Set 0: Textures
layout(set = 0, binding = 0, rgba32f) uniform readonly  image2D plates_texture;
layout(set = 0, binding = 1, rgba32f) uniform           image2D crust_age_texture;
layout(set = 0, binding = 2, rgba32f) uniform           image2D geo_texture;

// Set 1: Paramètres
layout(set = 1, binding = 0) uniform Params {
    uint width;
    uint height;
    float spreading_rate;    // km/Ma (typiquement 20-80)
    float planet_radius;     // km (Terre = 6371)
    float max_age;           // Ma (typiquement 200 Ma max pour croûte océanique)
    float subsidence_coeff;  // Subsidence à 100 Ma, en mètres
    float sea_level;
    float padding2;
} params;

// ============================================================================
// CONSTANTES
// ============================================================================

const float NO_SEED = -1.0;
const float PI = 3.14159265359;

// ============================================================================
// FONCTIONS DE BRUIT POUR RELIEF OCÉANIQUE
// ============================================================================

// Hash simple pour bruit
uint hashOcean(uint x) {
    x ^= x >> 16;
    x *= 0x85ebca6bu;
    x ^= x >> 13;
    x *= 0xc2b2ae35u;
    x ^= x >> 16;
    return x;
}

float randOcean(uint h) {
    return float(h) / 4294967295.0;
}

// Bruit de valeur 3D évalué sur la sphère unité : continu à la couture
// longitudinale par construction et sans étirement près des pôles.
float oceanNoise3D(vec3 p, uint seed) {
    vec3 shifted = p + vec3(1000.0);
    uvec3 i0 = uvec3(floor(shifted));
    vec3 f = fract(shifted);
    vec3 u = f * f * (3.0 - 2.0 * f);
    float corners[8];
    for (int k = 0; k < 8; k++) {
        uvec3 c = i0 + uvec3(uint(k & 1), uint((k >> 1) & 1), uint((k >> 2) & 1));
        corners[k] = randOcean(hashOcean(c.x + seed) ^ hashOcean(c.y + 7919u) ^ hashOcean(c.z * 31u + 104729u));
    }
    float x00 = mix(corners[0], corners[1], u.x);
    float x10 = mix(corners[2], corners[3], u.x);
    float x01 = mix(corners[4], corners[5], u.x);
    float x11 = mix(corners[6], corners[7], u.x);
    return mix(mix(x00, x10, u.y), mix(x01, x11, u.y), u.z) * 2.0 - 1.0;
}

// fBm bathymétrique sur la sphère. La fréquence de base 15 / (2 pi) conserve
// l'ancienne échelle de 15 cellules de bruit sur la circonférence équatoriale.
float oceanFbmSphere(vec3 unit_point, int octaves, uint seed) {
    vec3 p = pg_noise_rotate(unit_point) * (15.0 / 6.28318530718);
    float value = 0.0;
    float amplitude = 1.0;
    float frequency = 1.0;
    float total = 0.0;

    for (int i = 0; i < octaves; i++) {
        value += amplitude * oceanNoise3D(p * frequency, seed + uint(i) * 1000u);
        total += amplitude;
        amplitude *= 0.5;
        frequency *= 2.0;
    }

    return value / total;
}

// ============================================================================
// MAIN SHADER
// ============================================================================

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    
    // Bounds check
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }
    
    // Lire les données JFA
    vec4 jfa_data = imageLoad(crust_age_texture, pixel);
    float seed_x = jfa_data.r;
    float seed_y = jfa_data.g;
    float dist_sq = jfa_data.b;
    float valid = jfa_data.a;
    
    // Si pas de seed trouvé, ce n'est pas de la croûte océanique propagée
    if (seed_x == NO_SEED || valid < 0.5) {
        // Pas de croûte océanique active - marquer comme continental
        vec4 result = vec4(
            -1.0,            // R: pas de distance
            -1.0,            // G: âge invalide (continental)
            0.0,             // B: pas de subsidence
            0.0              // A: invalide
        );
        imageStore(crust_age_texture, pixel, result);
        return;
    }
    
    // === CALCUL DE LA DISTANCE EN KM ===
    
    // Distance géodésique réelle (km) entre la cellule et la cellule de
    // dorsale retenue par le JFA, d'après le contrat de grille.
    ivec2 seed_cell = ivec2(int(seed_x), int(seed_y));
    float dist_km = pg_cell_distance_km(
        pixel, seed_cell, params.width, params.height, params.planet_radius
    );
    
    // === CALCUL DE L'ÂGE ===
    
    // Âge = distance / taux d'expansion
    // spreading_rate est en km/Ma (kilomètres par million d'années)
    // Pour une dorsale symétrique, chaque côté s'éloigne à spreading_rate/2
    // Donc age = distance / (spreading_rate / 2) = 2 * distance / spreading_rate
    float safe_spreading_rate = max(params.spreading_rate, 0.001);
    float safe_max_age = max(params.max_age, 0.0);
    float safe_subsidence_coeff = max(params.subsidence_coeff, 0.0);
    float age_ma = (2.0 * dist_km) / safe_spreading_rate;
    
    // Plafonner l'âge (la croûte océanique ne dépasse pas ~200 Ma avant subduction)
    age_ma = min(age_ma, safe_max_age);
    
    // === CALCUL DE LA SUBSIDENCE THERMIQUE ===
    
    // Le paramètre utilisateur représente la subsidence à 100 Ma. L'ancienne
    // implémentation ignorait complètement ce paramètre et imposait 365*sqrt(t).
    
    float subsidence = 0.0;
    if (age_ma > 0.0) {
        subsidence = safe_subsidence_coeff * sqrt(age_ma / 100.0);

        // Utiliser le même modèle paramétré pour le plafond, au lieu d'une
        // seconde constante indépendante de l'interface.
        float max_subsidence = safe_subsidence_coeff * sqrt(safe_max_age / 100.0);
        subsidence = min(subsidence, max_subsidence);
    }
    
    // Charger la croûte locale avant d'écrire le résultat. Les cellules
    // émergées restent explicitement continentales dans la carte d'âge.
    vec4 geo = imageLoad(geo_texture, pixel);
    float height = geo.r;

    if (height >= params.sea_level) {
        imageStore(crust_age_texture, pixel, vec4(-1.0, -1.0, 0.0, 0.0));
        return;
    }

    // === ÉCRITURE DU RÉSULTAT OCÉANIQUE ===
    vec4 result = vec4(
        dist_km,         // R: distance en km
        age_ma,          // G: âge en Ma
        subsidence,      // B: subsidence en mètres
        1.0              // A: marqueur de validité
    );
    imageStore(crust_age_texture, pixel, result);

    // === APPLIQUER LA SUBSIDENCE À LA GEO_TEXTURE ===
    
    // La subsidence océanique ne doit jamais convertir une plaine continentale
    // basse en fond marin. Elle ne s'applique qu'aux cellules déjà immergées.
    if (height < params.sea_level && age_ma > 0.0 && age_ma <= params.max_age) {
        // La subsidence REMPLACE l'élévation de base pour les zones océaniques
        // Référence: dorsale à -2600m, puis subsidence ajoute de la profondeur
        float ridge_depth = params.sea_level - 2600.0;
        
        // === TRANSITION GRADUELLE PLATEAU CONTINENTAL ===
        // shelf_factor: 0 = océan profond, 1 = terre émergée
        float shelf_factor = smoothstep(params.sea_level - 200.0, params.sea_level, height);
        
        // Calcul de la profondeur totale selon le modèle de refroidissement.
        float ocean_depth = ridge_depth - subsidence;

        // Mélanger avec la hauteur existante pour lisser la transition. La
        // confiance dans l'âge croît progressivement loin de la dorsale.
        float age_factor = smoothstep(0.0, 50.0, age_ma);
        float blend_factor = age_factor * 0.62 * (1.0 - shelf_factor * 0.75);
        height = mix(height, ocean_depth, blend_factor);

        // Conserver un plateau continental peu profond près du niveau marin.
        if (height > params.sea_level - 250.0 && height < params.sea_level - 20.0) {
            float shelf_target = params.sea_level - 100.0;
            float coastal_blend = smoothstep(params.sea_level - 250.0, params.sea_level - 80.0, height);
            height = mix(height, shelf_target, coastal_blend * 0.4);
        }

        // Relief bathymétrique uniquement sur le plancher océanique profond.
        if (height < params.sea_level - 500.0) {
            vec3 ocean_point = pg_cell_unit_vector(pixel, params.width, params.height);
            float ocean_relief = oceanFbmSphere(ocean_point, 4, 12345u);
            height += ocean_relief * 300.0;

            // Le canal A est maintenant un signal divergent localisé.
            float boundary_signal = imageLoad(plates_texture, pixel).a;
            if (boundary_signal < -0.3) {
                height += 220.0 * clamp((-boundary_signal - 0.3) / 0.7, 0.0, 1.0);
            }
        }
        
        // Mettre à jour la colonne d'eau
        if (height < params.sea_level) {
            geo.a = params.sea_level - height;
        }
        
        geo.r = height;
        imageStore(geo_texture, pixel, geo);
    }
}
