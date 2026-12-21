#[compute]
#version 450

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D geo_texture;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2D elevation_colored;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2D elevation_grey;
layout(set = 0, binding = 3, rgba8) uniform writeonly image2D water_overlay;

// entries[0..color_count-1] = vec4(threshold, r, g, b)
// entries[grey_offset..grey_offset+grey_count-1] = same for greyscale.
// entries[grey_offset+grey_count] = waterless_min, waterless_max, radius_km
// (0 disables relief shading), unused.
layout(set = 1, binding = 0, std430) readonly buffer ElevationPalette {
    vec4 entries[];
} palette;

layout(push_constant, std430) uniform ExportParams {
    uint width;
    uint height;
    float sea_level;
    uint has_water;
    uint color_count;
    uint grey_offset;
    uint grey_count;
    uint padding;
} params;

// Ombrage du relief (lot « cartes embellies »). Les constantes sont dupliquées
// dans PGExporter._topography_shade_factor (repli CPU) : garder les deux en phase.
const float PI = 3.14159265358979323846;
const float TAU = 6.28318530717958647692;
// Exagération verticale : une cellule fait ~1 km, une pente de 10 % ne
// donnerait qu'un ombrage imperceptible sans elle.
const float SHADE_EXAGGERATION = 6.0;
const float LAND_SHADE_STRENGTH = 0.75;
// Le fond marin reste à peine modelé : un ombrage fort y ferait ressortir les
// bosses rondes du bruit de grande longueur d'onde.
const float SEA_SHADE_STRENGTH = 0.15;

float heightAt(int x, int y) {
    int w = int(params.width);
    int px = ((x % w) + w) % w;
    int py = clamp(y, 0, int(params.height) - 1);
    return imageLoad(geo_texture, ivec2(px, py)).r;
}

float latitudeOfRow(int y) {
    int py = clamp(y, 0, int(params.height) - 1);
    float v = (float(py) + 0.5) / float(params.height);
    return asin(clamp(1.0 - 2.0 * v, -1.0, 1.0));
}

vec3 lightDirection(float azimuth_deg, float altitude_deg) {
    float az = radians(azimuth_deg);
    float alt = radians(altitude_deg);
    return vec3(sin(az) * cos(alt), cos(az) * cos(alt), sin(alt));
}

// Éclairage multidirectionnel normalisé : 1 sur terrain plat, < 1 sur les
// versants à l'ombre (sud-est), > 1 sur les versants éclairés (nord-ouest).
float shadeFactor(ivec2 pos, float radius_km) {
    float radius_m = max(radius_km, 1.0) * 1000.0;
    float lat = latitudeOfRow(pos.y);
    float dx_m = max(radius_m * (TAU / float(params.width)) * max(cos(lat), 0.02), 1.0);
    float dy_m = max(radius_m * abs(latitudeOfRow(pos.y - 1) - latitudeOfRow(pos.y + 1)), 1.0);
    float dzdx = (heightAt(pos.x + 1, pos.y) - heightAt(pos.x - 1, pos.y)) / (2.0 * dx_m);
    float dzdy = (heightAt(pos.x, pos.y + 1) - heightAt(pos.x, pos.y - 1)) / dy_m;
    vec3 n = normalize(vec3(-dzdx * SHADE_EXAGGERATION, dzdy * SHADE_EXAGGERATION, 1.0));
    vec3 l1 = lightDirection(315.0, 45.0);
    vec3 l2 = lightDirection(270.0, 55.0);
    vec3 l3 = lightDirection(0.0, 60.0);
    float shade = 0.6 * max(dot(n, l1), 0.0) + 0.2 * max(dot(n, l2), 0.0)
        + 0.2 * max(dot(n, l3), 0.0);
    float flat_shade = 0.6 * l1.z + 0.2 * l2.z + 0.2 * l3.z;
    return shade / flat_shade;
}

vec3 applyShade(vec3 color, float factor, float strength) {
    float s = (factor - 1.0) * strength;
    if (s > 0.0) return color + (vec3(1.0) - color) * min(s, 1.0) * 0.6;
    return color * (1.0 + max(s, -0.7));
}

int roundLikeGDScript(float value) {
    return value >= 0.0 ? int(floor(value + 0.5)) : int(ceil(value - 0.5));
}

vec3 paletteColor(int elevation, uint offset, uint count) {
    if (count == 0u) return vec3(0.0);
    int first_threshold = int(palette.entries[offset].x);
    int last_threshold = int(palette.entries[offset + count - 1u].x);
    if (elevation <= first_threshold) return palette.entries[offset].yzw;
    if (elevation >= last_threshold) return palette.entries[offset + count - 1u].yzw;

    uint low = 1u;
    uint high = count - 1u;
    while (low < high) {
        uint middle = (low + high) >> 1u;
        if (elevation <= int(palette.entries[offset + middle].x)) high = middle;
        else low = middle + 1u;
    }
    vec4 upper = palette.entries[offset + low];
    vec4 lower = palette.entries[offset + low - 1u];
    int lower_height = int(lower.x);
    int upper_height = int(upper.x);
    float span = float(max(upper_height - lower_height, 1));
    float blend = clamp(float(elevation - lower_height) / span, 0.0, 1.0);
    return mix(lower.yzw, upper.yzw, blend);
}

void main() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.x >= int(params.width) || pos.y >= int(params.height)) return;

    vec4 geo = imageLoad(geo_texture, pos);
    int relative_elevation = roundLikeGDScript(geo.r - params.sea_level);
    int colored_elevation = relative_elevation;
    if (params.has_water == 0u) {
        // The dry relief range follows the two palettes in their existing
        // storage buffer. Keeping it there preserves the original 32-byte
        // push-constant ABI used by Godot's cached Vulkan pipeline reflection.
        vec2 waterless_range = palette.entries[
            params.grey_offset + params.grey_count
        ].xy;
        float span = max(
            waterless_range.y - waterless_range.x,
            1.0
        );
        float normalized = clamp(
            (float(relative_elevation) - waterless_range.x) / span,
            0.0,
            1.0
        );
        // A dry basin below the arbitrary elevation datum is still land. Map
        // the full dry relief into the positive land palette instead of using
        // ocean blues; the greyscale map keeps the physical signed elevation.
        colored_elevation = roundLikeGDScript(
            mix(20.0, 6000.0, pow(normalized, 0.88))
        );
    }
    vec3 colored = paletteColor(colored_elevation, 0u, params.color_count);
    vec4 shade_settings = palette.entries[params.grey_offset + params.grey_count];
    if (shade_settings.z > 0.0) {
        bool land = params.has_water == 0u || relative_elevation >= 0;
        colored = applyShade(
            colored, shadeFactor(pos, shade_settings.z),
            land ? LAND_SHADE_STRENGTH : SEA_SHADE_STRENGTH
        );
    }
    vec3 grey = paletteColor(relative_elevation, params.grey_offset, params.grey_count);
    imageStore(elevation_colored, pos, vec4(colored, 1.0));
    imageStore(elevation_grey, pos, vec4(grey, 1.0));
    if (params.has_water != 0u && geo.a > 0.0) {
        imageStore(water_overlay, pos, vec4(0.2, 0.4, 0.8, 1.0));
    } else {
        imageStore(water_overlay, pos, vec4(0.0));
    }
}
