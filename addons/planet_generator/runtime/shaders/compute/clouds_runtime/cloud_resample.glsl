#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/cloud_runtime_common.glslinc"

// ============================================================================
// CLOUD RESAMPLE - champs de la génération vers la grille de simulation (L17)
// ============================================================================
// Rééchantillonne une texture source RGBA32F (de n'importe quelle taille, même
// projection de Lambert) vers une texture d'environnement de la simulation :
// pour chaque canal de destination k, `map[k]` désigne le canal source (-1 =
// canal inchangé) et `scale[k]` le facteur appliqué. Le sous-échantillonnage
// moyenne plusieurs prises bilinéaires pour ne pas créer de crénelage.
//   mode 0 : champ continu ;
//   mode 1 : masque d'eau (R8 normalisé, 1/255 = eau salée) -> océan 0/1.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D src_image;
layout(set = 0, binding = 1, rgba32f) uniform image2D dst_image;

layout(push_constant, std430) uniform Params {
    uint src_w;
    uint src_h;
    uint dst_w;
    uint dst_h;
    ivec4 map;
    vec4 scale;
    uint mode;
    uint pad0;
    uint pad1;
    uint pad2;
} params;

PG_CLOUD_BILINEAR(sample_src, src_image)

vec4 tap(vec2 pos) {
    if (params.mode == 1u) {
        vec4 s = imageLoad(src_image, pg_wrap_cell(ivec2(floor(pos)), params.src_w, params.src_h));
        float ocean = abs(s.x * 255.0 - 1.0) < 0.5 ? 1.0 : 0.0;
        return vec4(ocean);
    }
    return sample_src(pos, params.src_w, params.src_h);
}

void main() {
    ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
    if (cell.x >= int(params.dst_w) || cell.y >= int(params.dst_h)) {
        return;
    }
    vec2 ratio = vec2(float(params.src_w) / float(params.dst_w),
        float(params.src_h) / float(params.dst_h));
    ivec2 taps = clamp(ivec2(ceil(ratio)), ivec2(1), ivec2(6));
    vec2 base = (vec2(cell)) * ratio;
    vec4 sum = vec4(0.0);
    for (int j = 0; j < taps.y; j++) {
        for (int i = 0; i < taps.x; i++) {
            vec2 sub = (vec2(float(i), float(j)) + 0.5) / vec2(taps);
            sum += tap(base + sub * ratio);
        }
    }
    vec4 value = sum / float(taps.x * taps.y);
    vec4 dst = imageLoad(dst_image, cell);
    for (int k = 0; k < 4; k++) {
        if (params.map[k] >= 0) {
            dst[k] = value[params.map[k]] * params.scale[k];
        }
    }
    imageStore(dst_image, cell, dst);
}
