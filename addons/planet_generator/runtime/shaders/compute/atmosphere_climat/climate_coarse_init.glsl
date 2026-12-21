#[compute]
#version 450

// ============================================================================
// CLIMATE COARSE INIT - Grille atmosphérique grossière (lot L10)
// ============================================================================
// Le climat de grande échelle (vents, transport d'humidité, continentalité)
// est calculé sur une grille grossière de même projection équivalente que la
// carte. Chaque cellule grossière agrège un bloc de cellules fines :
//   R = altitude moyenne de la surface atmosphérique (m au-dessus de la mer ;
//       la mer compte pour 0 : l'air suit la surface libre, pas le fond)
//   G = fraction d'eau (cellules sous le niveau de la mer)
//   B = altitude maximale du bloc (m au-dessus de la mer)
//   A = 0
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba32f) uniform writeonly image2D coarse_geo;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    uint coarse_width;
    uint coarse_height;
    float sea_level;
    float _pad0;
    float _pad1;
    float _pad2;
} params;

void main() {
    ivec2 c = ivec2(gl_GlobalInvocationID.xy);
    if (c.x >= int(params.coarse_width) || c.y >= int(params.coarse_height)) {
        return;
    }
    vec2 scale = vec2(float(params.width) / float(params.coarse_width),
                      float(params.height) / float(params.coarse_height));
    ivec2 start = ivec2(floor(vec2(c) * scale));
    ivec2 stop = max(ivec2(floor(vec2(c + 1) * scale)), start + 1);
    stop = min(stop, ivec2(int(params.width), int(params.height)));
    float sum_h = 0.0;
    float sum_water = 0.0;
    float max_h = 0.0;
    float count = 0.0;
    for (int y = start.y; y < stop.y; y++) {
        for (int x = start.x; x < stop.x; x++) {
            float h = imageLoad(geo_texture, ivec2(x, y)).r - params.sea_level;
            float above = max(h, 0.0);
            sum_h += above;
            max_h = max(max_h, above);
            sum_water += h < 0.0 ? 1.0 : 0.0;
            count += 1.0;
        }
    }
    count = max(count, 1.0);
    imageStore(coarse_geo, c, vec4(sum_h / count, sum_water / count, max_h, 0.0));
}
