#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"

// ============================================================================
// CLOUD INIT STATE - état initial de la simulation de nuages (lot L17)
// ============================================================================
// L'eau nuageuse initiale est déduite de l'opacité de la carte de nuages de la
// génération (env1.A, 0 = ciel clair) en inversant alpha = 1 - exp(-c / c0) ;
// la vapeur démarre à la valeur climatologique de L10 (eau précipitable) ; chaque cellule
// est sa propre étiquette lagrangienne.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D env0;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D env1;
layout(set = 0, binding = 2, rgba32f) uniform writeonly image2D state_out;
layout(set = 0, binding = 3, rgba32f) uniform writeonly image2D label_out;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    float humidity_gain;
    float cloud_scale;     // 0 = pas de nuages initiaux
} params;

void main() {
    ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
    if (cell.x >= int(params.width) || cell.y >= int(params.height)) {
        return;
    }
    vec4 e0 = imageLoad(env0, cell);
    vec4 e1 = imageLoad(env1, cell);
    float alpha = clamp(e1.w * params.cloud_scale, 0.0, 0.97);
    float c = -PG_CLOUD_OPACITY_SCALE_MM * log(1.0 - alpha);
    float v = max(e0.z, 0.3);
    imageStore(state_out, cell, vec4(c, v, 0.0, 0.0));
    imageStore(label_out, cell, vec4(pg_cell_unit_vector(cell, params.width, params.height), 1.0));
}
