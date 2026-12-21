#[compute]
#version 450

// Trait de côte sur une carte RGBA8 déjà colorée (température, précipitations).
// Seuls les pixels de terre qui touchent l'eau (4-voisinage) sont assombris :
// la ligne fait un pixel et ne déborde pas sur la mer. Les autres pixels sont
// recopiés à l'identique, ce qui garde le décodage de la palette par le
// visualiseur partout ailleurs.

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, r8ui) uniform readonly uimage2D water_mask;
layout(set = 0, binding = 1, rgba8) uniform readonly image2D source_map;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D output_map;

layout(push_constant, std430) uniform CoastParams {
    uint width;
    uint height;
    uint padding0;
    uint padding1;
} params;

const vec3 COAST_COLOR = vec3(0.157, 0.192, 0.216);
const float COAST_MIX = 0.6;

bool isWater(int x, int y) {
    int w = int(params.width);
    int px = ((x % w) + w) % w;
    return imageLoad(water_mask, ivec2(px, y)).r != 0u;
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) return;
    vec4 color = imageLoad(source_map, pos);
    if (!isWater(pos.x, pos.y)) {
        bool coast = isWater(pos.x - 1, pos.y) || isWater(pos.x + 1, pos.y)
            || (pos.y > 0 && isWater(pos.x, pos.y - 1))
            || (pos.y + 1 < int(params.height) && isWater(pos.x, pos.y + 1));
        if (coast) color.rgb = mix(color.rgb, COAST_COLOR, COAST_MIX);
    }
    imageStore(output_map, pos, color);
}
