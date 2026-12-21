#[compute]
#version 450

// GPU port of PGCartographicRenderer.render_full_map (milestone 6 palette map).
// Pixel rules mirror the GDScript reference one for one: palette colour, water
// darkening, hillshade on land, biome modulation, minor/major contours and
// coastline. Only float precision differs (GDScript computes in double), which
// can move a contour or rounding by one step on a handful of pixels.
// Markers are drawn on the CPU after readback (a few pixels).

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, r8ui) uniform readonly uimage2D water_mask;
layout(set = 0, binding = 2, r32ui) uniform readonly uimage2D biome_id;
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D output_map;

// entries[0] saltwater.rgb, hillshade_strength
// entries[1] freshwater.rgb, biome_modulation_strength
// entries[2] coastline.rgb
// entries[3] minor_contour.rgb
// entries[4] major_contour.rgb
// entries[5] sea_level, radius_km, minor_interval_m, major_interval_m
// entries[6] waterless_min, waterless_max
// entries[7..] terrain stops: threshold_m, r, g, b (sorted by threshold)
layout(set = 1, binding = 0, std430) readonly buffer CartographyPalette {
    vec4 entries[];
} palette;

layout(push_constant, std430) uniform CartographyParams {
    uint width;
    uint height;
    uint stop_count;
    uint flags; // bit 0: waterless surface, bit 1: biome layer available
} params;

const uint STOP_OFFSET = 7u;
const float PI = 3.14159265358979323846;
const float TAU = 6.28318530717958647692;

float heightAt(int x, int y) {
    int w = int(params.width);
    int px = ((x % w) + w) % w;
    int py = clamp(y, 0, int(params.height) - 1);
    return imageLoad(geo_texture, ivec2(px, py)).r;
}

uint waterAt(int x, int y) {
    return imageLoad(water_mask, ivec2(x, y)).r;
}

float latitudeOfRow(int y) {
    int py = clamp(y, 0, int(params.height) - 1);
    float v = (float(py) + 0.5) / float(params.height);
    return asin(clamp(1.0 - 2.0 * v, -1.0, 1.0));
}

vec3 colorForElevation(float height_m) {
    uint count = params.stop_count;
    if (count == 0u) return vec3(0.0);
    vec4 first_stop = palette.entries[STOP_OFFSET];
    vec4 last_stop = palette.entries[STOP_OFFSET + count - 1u];
    if (height_m <= first_stop.x) return first_stop.yzw;
    if (height_m >= last_stop.x) return last_stop.yzw;
    for (uint i = 1u; i < count; i++) {
        vec4 upper = palette.entries[STOP_OFFSET + i];
        if (height_m <= upper.x) {
            vec4 lower = palette.entries[STOP_OFFSET + i - 1u];
            float span = max(upper.x - lower.x, 0.000001);
            float t = clamp((height_m - lower.x) / span, 0.0, 1.0);
            return mix(lower.yzw, upper.yzw, t);
        }
    }
    return last_stop.yzw;
}

float waterlessPaletteElevation(float relative_height, float minimum_height, float maximum_height) {
    float normalized = clamp(
        (relative_height - minimum_height) / max(maximum_height - minimum_height, 1.0),
        0.0, 1.0
    );
    return mix(20.0, 6000.0, pow(normalized, 0.88));
}

float hillshade(int x, int y, float radius_km) {
    float lat = latitudeOfRow(y);
    float dlon = TAU / float(params.width);
    float dx_m = max(radius_km * 1000.0 * dlon * max(cos(lat), 0.02), 1.0);
    float lat0 = latitudeOfRow(max(y - 1, 0));
    float lat1 = latitudeOfRow(min(y + 1, int(params.height) - 1));
    float dy_m = max(radius_km * 1000.0 * abs(lat1 - lat0), 1.0);
    float dzdx = (heightAt(x + 1, y) - heightAt(x - 1, y)) / (2.0 * dx_m);
    float dzdy = (heightAt(x, y + 1) - heightAt(x, y - 1)) / (2.0 * dy_m);
    vec3 normal = normalize(vec3(-dzdx, 1.0, -dzdy));
    vec3 light = normalize(vec3(-0.55, 0.78, -0.30));
    return clamp(dot(normal, light) * 0.5 + 0.5, 0.0, 1.0);
}

uint hashU32(uint value) {
    value ^= value >> 16;
    value *= 0x7FEB352Du;
    value ^= value >> 15;
    value *= 0x846CA68Bu;
    value ^= value >> 16;
    return value;
}

vec3 lightened(vec3 c, float amount) { return c + (vec3(1.0) - c) * amount; }
vec3 darkened(vec3 c, float amount) { return c * (1.0 - amount); }

vec3 modulateBiome(vec3 color, uint biome, float strength) {
    if (strength <= 0.0 || biome == 0xFFFFFFFFu) return color;
    uint h = hashU32(biome * 2654435761u);
    float s = (float(h & 0xFFFFu) / 65535.0) * 2.0 - 1.0;
    return darkened(lightened(color, max(s, 0.0) * strength), max(-s, 0.0) * strength);
}

float contourRelative(float h, uint water_type, float sea_level, bool waterless, float waterless_min) {
    if (waterless) return h - sea_level - waterless_min;
    if (water_type != 0u) return abs(h - sea_level);
    return max(h - sea_level, 0.0);
}

int contourKind(int x, int y, float height_m, uint water_type, float sea_level,
        vec2 intervals, bool waterless, float waterless_min) {
    float relative = contourRelative(height_m, water_type, sea_level, waterless, waterless_min);
    int minor_band = int(floor(relative / intervals.x));
    int major_band = int(floor(relative / intervals.y));
    for (int i = 0; i < 2; i++) {
        ivec2 offset = i == 0 ? ivec2(1, 0) : ivec2(0, 1);
        float nh = heightAt(x + offset.x, y + offset.y);
        // The neighbour uses the centre cell's water type, as the reference does.
        float nrel = contourRelative(nh, water_type, sea_level, waterless, waterless_min);
        if (int(floor(nrel / intervals.y)) != major_band) return 2;
        if (int(floor(nrel / intervals.x)) != minor_band) return 1;
    }
    return 0;
}

bool isCoast(int x, int y) {
    int w = int(params.width);
    bool water = waterAt(x, y) != 0u;
    ivec2 offsets[4] = ivec2[4](ivec2(-1, 0), ivec2(1, 0), ivec2(0, -1), ivec2(0, 1));
    for (int i = 0; i < 4; i++) {
        int ny = y + offsets[i].y;
        if (ny < 0 || ny >= int(params.height)) continue;
        int nx = ((x + offsets[i].x) % w + w) % w;
        if ((waterAt(nx, ny) != 0u) != water) return true;
    }
    return false;
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) return;

    vec4 globals = palette.entries[5];
    float sea_level = globals.x;
    float radius_km = globals.y;
    vec2 intervals = globals.zw;
    vec2 waterless_range = palette.entries[6].xy;
    bool waterless = (params.flags & 1u) != 0u;
    bool has_biome = (params.flags & 2u) != 0u;

    float height_m = imageLoad(geo_texture, pos).r;
    uint water_type = waterAt(pos.x, pos.y);

    vec3 color;
    if (water_type == 1u) {
        // Bathymétrie en teintes de la palette (bleus plus sombres en profondeur).
        color = colorForElevation(min(height_m - sea_level, -1.0));
    } else if (water_type == 2u) {
        color = palette.entries[1].rgb;
    } else {
        float palette_height = height_m;
        if (waterless) {
            palette_height = waterlessPaletteElevation(
                height_m - sea_level, waterless_range.x, waterless_range.y
            );
        }
        color = colorForElevation(palette_height);
    }

    if (water_type == 0u) {
        float shade = hillshade(pos.x, pos.y, radius_km);
        float strength = palette.entries[0].w;
        color *= mix(1.0 - strength, 1.0 + strength * 0.55, shade);
        if (has_biome) {
            uint biome = imageLoad(biome_id, pos).r;
            color = modulateBiome(color, biome, palette.entries[1].w);
        }
    }

    int contour_kind = contourKind(pos.x, pos.y, height_m, water_type, sea_level,
        intervals, waterless, waterless_range.x);
    if (water_type != 0u) {
        // En mer, seulement les isobathes majeures, en bleu assombri.
        if (contour_kind == 2) color *= 0.82;
    } else if (contour_kind == 2) {
        color = mix(color, palette.entries[4].rgb, 0.55);
    } else if (contour_kind == 1) {
        color = mix(color, palette.entries[3].rgb, 0.32);
    }
    if (isCoast(pos.x, pos.y)) {
        color = mix(color, palette.entries[2].rgb, 0.82);
    }
    // Same quantisation as the reference: clamp(round(c * 255)).
    vec3 quantized = clamp(floor(color * 255.0 + 0.5), 0.0, 255.0) / 255.0;
    imageStore(output_map, pos, vec4(quantized, 1.0));
}
