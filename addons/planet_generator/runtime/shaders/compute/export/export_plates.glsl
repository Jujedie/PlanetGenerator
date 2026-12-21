#[compute]
#version 450

// GPU port of PGPlanetExporter._export_plates_map (plaques_map.png and
// plaques_bordures_map.png), same rules as the former GDScript loop.

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D plates_texture;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2D plates_colored;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D plates_borders;

layout(push_constant, std430) uniform PlatesParams {
    uint width;
    uint height;
    uint padding0;
    uint padding1;
} params;

const vec3 PLATE_COLORS[12] = vec3[12](
    vec3(0.8, 0.2, 0.2), vec3(0.2, 0.8, 0.2), vec3(0.2, 0.2, 0.8),
    vec3(0.8, 0.8, 0.2), vec3(0.8, 0.2, 0.8), vec3(0.2, 0.8, 0.8),
    vec3(0.9, 0.5, 0.1), vec3(0.5, 0.2, 0.7), vec3(0.3, 0.6, 0.3),
    vec3(0.6, 0.3, 0.3), vec3(0.4, 0.4, 0.7), vec3(0.7, 0.7, 0.4)
);

// GDScript round(): half away from zero.
int roundAway(float value) {
    return value >= 0.0 ? int(floor(value + 0.5)) : int(ceil(value - 0.5));
}

int plateAt(int x, int y) {
    int w = int(params.width);
    int px = ((x % w) + w) % w;
    int py = clamp(y, 0, int(params.height) - 1);
    return roundAway(imageLoad(plates_texture, ivec2(px, py)).r);
}

vec4 quantize(vec3 color) {
    return vec4(clamp(floor(color * 255.0 + 0.5), 0.0, 255.0) / 255.0, 1.0);
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) return;
    vec4 plate = imageLoad(plates_texture, pos);
    int plate_id = roundAway(plate.r);
    float convergence = plate.a;
    vec3 color = PLATE_COLORS[((plate_id % 12) + 12) % 12];
    if (abs(convergence) > 0.5) {
        // Color.darkened(0.2) / Color.lightened(0.2)
        color = convergence > 0.0 ? color * 0.8 : color + (vec3(1.0) - color) * 0.2;
    }
    imageStore(plates_colored, pos, quantize(color));

    bool is_border = false;
    for (int dx = -1; dx <= 1 && !is_border; dx++) {
        for (int dy = -1; dy <= 1; dy++) {
            if (dx == 0 && dy == 0) continue;
            if (plateAt(pos.x + dx, pos.y + dy) != plate_id) {
                is_border = true;
                break;
            }
        }
    }
    vec4 border = vec4(0.0);
    if (is_border) {
        vec3 border_color = vec3(1.0, 0.5, 0.0);
        if (convergence > 0.5) border_color = vec3(1.0, 0.0, 0.0);
        else if (convergence < -0.5) border_color = vec3(0.0, 0.5, 1.0);
        border = quantize(border_color);
    }
    imageStore(plates_borders, pos, border);
}
