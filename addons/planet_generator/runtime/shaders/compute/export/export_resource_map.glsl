#[compute]
#version 450

// Carte PNG d'une ressource. Lit le masque multi-ressources (RGBA16UI, quatre
// emplacements (id << 8) | teneur, lot L12) : une ressource apparaît sur
// toutes les cellules où elle figure, pas seulement là où elle domine.

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;
layout(set = 0, binding = 0, rgba16ui) uniform readonly uimage2D resources_multi;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2D output_map;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    uint resource_id;
    uint color_r;
    uint color_g;
    uint color_b;
    uint padding0;
    uint padding1;
} params;

uint mulByte(uint a, uint b) {
    return (a * b + 127u) / 255u;
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) return;
    uvec4 slots = imageLoad(resources_multi, pos);
    uint grade = 0u;
    for (int s = 0; s < 4; s++) {
        if ((slots[s] & 0xFFu) != 0u && (slots[s] >> 8) == params.resource_id) {
            grade = slots[s] & 0xFFu;
        }
    }
    if (grade == 0u) {
        imageStore(output_map, pos, vec4(0.0));
        return;
    }
    // Opacité : même courbe que la couche dominante (smoothstep 0..0,3).
    float g = float(grade) / 255.0;
    float alpha = max(smoothstep(0.0, 0.3, g), 1.0 / 255.0);
    uvec4 rgba = uvec4(
        mulByte(params.color_r, grade),
        mulByte(params.color_g, grade),
        mulByte(params.color_b, grade),
        uint(round(alpha * 255.0))
    );
    imageStore(output_map, pos, vec4(rgba) / 255.0);
}
