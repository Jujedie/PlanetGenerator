#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT FINAL MAP — composition finale après advection fluide
// ============================================================================
// Lit le colorant après N itérations d'advection (gas_giant_advect.glsl) et
// compose une carte d'aspect « fluide marbré » calquée sur les cartes de
// géantes peintes (référence : Gaseous 01, shinyman) :
// - rouleaux de cisaillement : deux échelles de petits tourbillons sans
//   couleur propre enroulent les coordonnées du bruit, dans le sens du
//   cisaillement des jets (plus forts aux limites de bandes) ;
// - bandes aux limites gauchies par un bruit imbriqué (volutes), marbre doux
//   à l'intérieur avec lignes de niveau et filaments crème ;
// - ammoniac : chaque bande tire une teinte franche de la référence (rouille,
//   tan, olive, aubergine), les ceintures sombres sont des traits étroits et
//   tourmentés, écume crème au bord des zones ;
// - autres températures : rampe de ton par familles (couleurs du profil) ;
// - grands vortex en anneaux concentriques ondulés entourés d'un sillage ;
// - le colorant advecté (physique des jets et vortex) reste mêlé au ton ;
// - régime polaire : au-delà d'environ 60-65°, brume plus sombre et moins
//   contrastée (aérosols photochimiques des calottes de Jupiter et Saturne).
//
// Entrées :
// - dye_texture (RGBA32F)      : colorant advecté (gas_giant_advect.glsl)
// - velocity_texture (RGBA32F) : R = vx, G = vy, B = turbulence, A = vortex
// - climate_texture (RGBA32F)  : réservée pour compatibilité de binding ;
//                                les géantes ne lancent plus les cartes de
//                                climat terrestre
//
// Sortie :
// - final_map (RGBA8) : Carte finale colorée
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D dye_texture;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D velocity_texture;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D climate_texture;
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D final_map;

layout(set = 1, binding = 0, std140) uniform FinalParams {
    uint seed;
    uint width;
    uint height;
    uint vortex_count;
    float cylinder_radius;
    float avg_temperature;
    float band_count;
    float detail_gain;      // lot L16 : 0 = pas de détail fin (carte entière)
    float polar_lat_n;
    float polar_lat_s;
    float padding1;
    float padding2;
    vec4 zone_color;
    vec4 belt_color;
    vec4 accent_color;
    vec4 haze_color;
} params;

layout(set = 1, binding = 1, std430) readonly buffer JetProfile {
    vec4 profile[];
};

struct Vortex {
    vec4 a;
    vec4 b;
};
layout(set = 1, binding = 2, std430) readonly buffer Vortices {
    Vortex vortices[];
};

#include "res://addons/planet_generator/runtime/shaders/common/gas_giant_surface.glslinc"

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    int w = int(params.width);
    int h = int(params.height);
    if (pos.x >= w || pos.y >= h) return;

    float lat = pg_cell_latitude(pos, params.width, params.height);
    float lon = pg_cell_longitude(pos, params.width, params.height);
    vec3 color = gas_surface_color(lon, lat, imageLoad(dye_texture, pos).rgb, 0.0);
    imageStore(final_map, pos, vec4(color, 1.0));
}
