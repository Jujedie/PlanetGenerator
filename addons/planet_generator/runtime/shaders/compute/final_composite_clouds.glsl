#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/surface_lighting.glslinc"

// ============================================================================
// FINAL COMPOSITE CLOUDS - surface + nuages + ombres portées (lot L13)
// ============================================================================
// Entrées : final_map (surface sans nuages, RGBA8) et une couche de nuages en
// alpha droit (RGBA8 : rgb = couleur, a = opacité), soit la texture `clouds`
// de la génération, soit celle de la simulation runtime du lot L17.
// Sortie : carte composée (RGBA8). Le shader ne lit que des textures de même
// taille et ne dépend d'aucune autre couche : il peut tourner à chaque trame.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba8) uniform readonly image2D surface_map;
layout(set = 0, binding = 1, rgba8) uniform readonly image2D cloud_map;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D composite_map;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    float planet_radius_km;   // 0 = déduit de la grille (cellules de 1 km²)
    float cloud_height_km;    // altitude moyenne des sommets (défaut 6 km)
    float shadow_strength;    // 0..1, défaut 0.45
    float pad0;
    float pad1;
    float pad2;
} params;

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) {
        return;
    }
    uint w = params.width;
    uint h = params.height;
    float radius_km = params.planet_radius_km > 0.0
        ? params.planet_radius_km
        : pg_radius_km_from_grid(w, h, 1.0);

    vec3 surface = imageLoad(surface_map, pos).rgb;
    vec4 cloud = imageLoad(cloud_map, pos);

    // Le nuage qui ombre ce point se trouve du côté du soleil.
    vec2 offset = -pg_cloud_shadow_offset(pos, w, h, radius_km, params.cloud_height_km);
    ivec2 caster = pg_wrap_cell(pos + ivec2(round(offset)), w, h);
    float shadow_cover = imageLoad(cloud_map, caster).a;

    vec3 color = pg_composite_cloud(surface, cloud, shadow_cover, params.shadow_strength);
    imageStore(composite_map, pos, vec4(color, 1.0));
}
