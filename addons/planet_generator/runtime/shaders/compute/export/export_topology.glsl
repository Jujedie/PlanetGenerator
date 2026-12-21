#[compute]
#version 450

// GPU port of PGPlanetExporter._build_topology_overlay (topology_map.png).
// Three passes selected by params.mode, same rules as the GDScript reference:
//   0: relative elevation, horizontal box blur (longitude wraps) and the
//      global min/max of the relative elevation (dry-relief palette range);
//   1: vertical box blur (rows clamped at the poles);
//   2: contour classification (coast, major, minor) into an RGBA8 overlay.
// The blur sums its window directly instead of a rolling sum, so float
// rounding can move a contour by one pixel on rare cells.

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, std430) buffer HorizontalBlur { float values[]; } horizontal;
layout(set = 0, binding = 2, std430) buffer SmoothedElevation { float values[]; } smoothed;
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D overlay;
// Order-preserving uint encoding of floats: [0] = min, [1] = max.
layout(set = 0, binding = 4, std430) buffer ElevationRange { uint keys[2]; } elevation_range;

layout(push_constant, std430) uniform TopologyParams {
    uint width;
    uint height;
    int radius;
    uint mode;
    float sea_level;
    float minor_interval;
    float major_interval;
    uint padding;
} params;

uint orderedKey(float value) {
    uint bits = floatBitsToUint(value);
    return (bits & 0x80000000u) != 0u ? ~bits : (bits | 0x80000000u);
}

float relativeElevation(int x, int y) {
    int w = int(params.width);
    int px = ((x % w) + w) % w;
    return imageLoad(geo_texture, ivec2(px, y)).r - params.sea_level;
}

int crossingKind(float a, float b) {
    bool a_land = a >= 0.0;
    bool b_land = b >= 0.0;
    if (a_land != b_land) return 3;
    if (int(floor(a / params.major_interval)) != int(floor(b / params.major_interval))) return 2;
    if (int(floor(a / params.minor_interval)) != int(floor(b / params.minor_interval))) return 1;
    return 0;
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    int w = int(params.width);
    int h = int(params.height);
    if (pos.x >= w || pos.y >= h) return;
    int index = pos.y * w + pos.x;
    float inverse_window = 1.0 / float(params.radius * 2 + 1);

    if (params.mode == 0u) {
        float sum = 0.0;
        for (int dx = -params.radius; dx <= params.radius; dx++) {
            sum += relativeElevation(pos.x + dx, pos.y);
        }
        horizontal.values[index] = sum * inverse_window;
        uint key = orderedKey(relativeElevation(pos.x, pos.y));
        atomicMin(elevation_range.keys[0], key);
        atomicMax(elevation_range.keys[1], key);
    } else if (params.mode == 1u) {
        float sum = 0.0;
        for (int dy = -params.radius; dy <= params.radius; dy++) {
            int sy = clamp(pos.y + dy, 0, h - 1);
            sum += horizontal.values[sy * w + pos.x];
        }
        smoothed.values[index] = sum * inverse_window;
    } else {
        float center = smoothed.values[index];
        float right = smoothed.values[pos.y * w + ((pos.x + 1) % w)];
        float below = smoothed.values[min(pos.y + 1, h - 1) * w + pos.x];
        int kind = max(crossingKind(center, right), crossingKind(center, below));
        vec4 color = vec4(0.0);
        if (kind == 3) {
            color = vec4(238.0, 246.0, 241.0, 255.0) / 255.0;
        } else if (kind == 2) {
            color = vec4(250.0, 247.0, 235.0, 224.0) / 255.0;
        } else if (kind == 1) {
            color = vec4(250.0, 247.0, 235.0, 148.0) / 255.0;
        }
        imageStore(overlay, pos, color);
    }
}
